import Foundation

/// A cursor acknowledges complete transactions, independently of AppState.revision.
public struct SyncCursor: Codable, Equatable, Sendable {
    public let workspaceID: UUID
    public let generation: UUID
    public let position: Int64

    public init(workspaceID: UUID, generation: UUID, position: Int64) {
        self.workspaceID = workspaceID
        self.generation = generation
        self.position = position
    }

    public var token: String { "\(workspaceID).\(generation).\(position)" }

    public init?(token: String) {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let workspace = UUID(uuidString: String(parts[0])),
              let generation = UUID(uuidString: String(parts[1])), let position = Int64(parts[2]),
              position >= 0 else { return nil }
        self.init(workspaceID: workspace, generation: generation, position: position)
    }
}

public enum TaskPhase: String, Codable, Sendable {
    case queued, started, searching, verified, gap, adjusted, ready
    case waiting, resumed, completed, failed, cancelled
}

public enum ProgressReason: String, Codable, Sendable {
    case interrupted, approvalChanged, deliveryUnknown, insufficientEvidence, unavailable
    case invalidLookup, limit, stopped, invalidCheckpoint
}

public struct TaskProgress: Codable, Sendable, Equatable {
    public let workspaceID: UUID
    public let taskID: UUID
    public let chatID: UUID
    public let originMessageID: UUID
    public let attemptID: UUID?
    public let sequence: Int
    public let status: WorkStatus
    public let phase: TaskPhase
    public var operation: ProjectAction?
    public var workers: [AnalysisWorkerProgress]?
    public var subagents: [SubagentProgress]?
    public let stepID: UUID?
    public let verified: Int
    public let missing: Int
    public let reason: ProgressReason?
    public let date: Date

    public init(
        workspaceID: UUID,
        taskID: UUID,
        chatID: UUID,
        originMessageID: UUID,
        attemptID: UUID? = nil,
        sequence: Int,
        status: WorkStatus,
        phase: TaskPhase,
        stepID: UUID? = nil,
        verified: Int,
        missing: Int,
        reason: ProgressReason? = nil,
        date: Date
    ) {
        self.workspaceID = workspaceID
        self.taskID = taskID
        self.chatID = chatID
        self.originMessageID = originMessageID
        self.attemptID = attemptID
        self.sequence = sequence
        self.status = status
        self.phase = phase
        self.stepID = stepID
        self.verified = verified
        self.missing = missing
        self.reason = reason
        self.date = date
    }
}

public struct SyncBootstrap: Codable, Sendable {
    public let state: AppState
    public let cursor: SyncCursor
    public let progress: [TaskProgress]
    public let archivedProgress: [UUID: UUID]?
    /// Only an advertised host supports the independent, per-device Home projection.
    public let homeAgentVersion: Int?
    public let components: ComponentPublication?

    public init(
        state: AppState,
        cursor: SyncCursor,
        progress: [TaskProgress],
        archivedProgress: [UUID: UUID]? = nil,
        homeAgentVersion: Int? = nil,
        components: ComponentPublication? = nil
    ) {
        self.state = state
        self.cursor = cursor
        self.progress = progress
        self.archivedProgress = archivedProgress
        self.homeAgentVersion = homeAgentVersion
        self.components = components
    }
}

public struct ReplyPatch: Codable, Sendable {
    public func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encodeIfPresent(task.map { V1ReplyProjection(summary: $0) }, forKey: .task)
        try box.encode(chatID, forKey: .chatID)
        try box.encode(originMessageID, forKey: .originMessageID)
        try box.encodeIfPresent(message, forKey: .message)
        try box.encodeIfPresent(title, forKey: .title)
        try box.encodeIfPresent(modelID, forKey: .modelID)
    }

    public let task: RunSummary?
    public let chatID: UUID
    public let originMessageID: UUID
    public let message: Message?
    public let title: String?
    public let modelID: UUID?

    public init(
        task: RunSummary? = nil,
        chatID: UUID,
        originMessageID: UUID,
        message: Message? = nil,
        title: String? = nil,
        modelID: UUID? = nil
    ) {
        self.task = task
        self.chatID = chatID
        self.originMessageID = originMessageID
        self.message = message
        self.title = title
        self.modelID = modelID
    }
}

public struct SyncCommit: Codable, Sendable {
    public let position: Int64
    public let previousRevision: Int
    public let revision: Int
    public let events: [TaskProgress]
    public let patches: [ReplyPatch]
    public let metrics: UsageMetrics?
    public let invalidate: Bool

    public init(
        position: Int64,
        previousRevision: Int,
        revision: Int,
        events: [TaskProgress],
        patches: [ReplyPatch],
        metrics: UsageMetrics? = nil,
        invalidate: Bool
    ) {
        self.position = position
        self.previousRevision = previousRevision
        self.revision = revision
        self.events = events
        self.patches = patches
        self.metrics = metrics
        self.invalidate = invalidate
    }
}

public struct SyncPage: Codable, Sendable {
    public let cursor: SyncCursor
    public let revision: Int
    public let hasMore: Bool
    public let reset: Bool
    public let commits: [SyncCommit]
    public let components: ComponentPublication?

    public init(
        cursor: SyncCursor,
        revision: Int,
        hasMore: Bool,
        reset: Bool,
        commits: [SyncCommit],
        components: ComponentPublication? = nil
    ) {
        self.cursor = cursor
        self.revision = revision
        self.hasMore = hasMore
        self.reset = reset
        self.commits = commits
        self.components = components
    }
}

public struct TaskProgressPage: Codable, Sendable {
    public let summary: TaskProgress?
    public let events: [TaskProgress]
    public let reset: Bool
    public let hasMore: Bool

    public init(
        summary: TaskProgress? = nil,
        events: [TaskProgress],
        reset: Bool,
        hasMore: Bool
    ) {
        self.summary = summary
        self.events = events
        self.reset = reset
        self.hasMore = hasMore
    }
}
