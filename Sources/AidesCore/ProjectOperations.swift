import Foundation

public enum ApprovalMode: String, Codable, Sendable, CaseIterable {
    case ask, delegate, full
}

public struct ApprovalSetting: Codable, Sendable, Equatable {
    public let mode: ApprovalMode
    public let version: UUID
    /// A versioned return to project defaults. A missing field on an
    /// existing .ask record always means the user requested review.
    public let followsProjectAccess: Bool?

    package init(_ mode: ApprovalMode, followsProjectAccess: Bool = false) {
        self.mode = mode
        self.followsProjectAccess = followsProjectAccess ? true : nil
        version = UUID()
    }
}

public struct ChangeApproval: Codable, Sendable {
    public let mode: ApprovalMode
    public let previous: UUID?
    public let confirmed: Bool
    public let followsProjectAccess: Bool?

    public init(mode: ApprovalMode, previous: UUID?, confirmed: Bool, followsProjectAccess: Bool = false) {
        self.mode = mode
        self.previous = previous
        self.confirmed = confirmed
        self.followsProjectAccess = followsProjectAccess ? true : nil
    }
}

public enum ProjectPlatform: String, Codable, Sendable, CaseIterable {
    case trustedMac, untrustedMac, linux
}

public struct CheckBinding: Codable, Sendable, Equatable {
    public let id: UUID
    public let platform: ProjectPlatform
    public let canReport: Bool

    package init(id: UUID, platform: ProjectPlatform, canReport: Bool) {
        self.id = id
        self.platform = platform
        self.canReport = canReport
    }
}

/// A fresh capability is staged by the desktop on the hosting Mac. Paths
/// supplied in API requests cannot bind a remote filesystem.
public struct ProjectFolderChoice: Codable, Sendable {
    public let project: UUID
    public let area: UUID
    public let device: UUID
    public let path: String
    public let platform: ProjectPlatform
    public let canReport: Bool
    public let previous: UUID?
    public let createdAt: Date

    public init(project: UUID, area: UUID, device: UUID, folder: URL, platform: ProjectPlatform,
                canReport: Bool, previous: UUID?) {
        self.project = project
        self.area = area
        self.device = device
        self.path = folder.path
        self.platform = platform
        self.canReport = canReport
        self.previous = previous
        createdAt = .now
    }

    public func stage(in workspace: URL) throws -> UUID {
        let ticket = UUID()
        let root = workspace.appending(path: "ProjectChoices")
        try LocalImport.makeDirectory(root)
        try AppJSON.encoder().encode(self).write(to: root.appending(path: ticket.uuidString), options: .withoutOverwriting)
        return ticket
    }
}

public struct BindingChange: Codable, Sendable {
    public let ticket: UUID?
    public let remove: UUID?
    public init(ticket: UUID? = nil, remove: UUID? = nil) {
        self.ticket = ticket
        self.remove = remove
    }
}

/// A typed selection in the composer. No command string, executable, raw
/// destination, approver or change of isolation can be supplied by a model.
public struct ProjectIntent: Codable, Sendable, Equatable {
    public let binding: UUID
    public let policy: UUID?
    public let runCheck: Bool
    public let report: String?

    public init(binding: UUID, policy: UUID?, runCheck: Bool, report: String? = nil) {
        self.binding = binding
        self.policy = policy
        self.runCheck = runCheck
        self.report = report
    }

    enum Fields: String, CodingKey { case binding, policy, runCheck, report }
    private struct Key: CodingKey {
        let stringValue: String
        init?(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
    }
    public init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: Key.self).allKeys
        guard keys.allSatisfy({ Fields(rawValue: $0.stringValue) != nil }) else {
            throw StorageError("Unknown project check parameter.")
        }
        let values = try decoder.container(keyedBy: Fields.self)
        binding = try values.decode(UUID.self, forKey: .binding)
        policy = try values.decodeIfPresent(UUID.self, forKey: .policy)
        runCheck = try values.decode(Bool.self, forKey: .runCheck)
        report = try values.decodeIfPresent(String.self, forKey: .report)
    }
}

public enum ProjectAction: String, Codable, Sendable, CaseIterable {
    case inspect, validate, createReport, verifyReport
}

public enum OperationEnvironment: String, Codable, Sendable {
    case native, seatbelt, linuxVM
}

public enum OperationStatus: String, Codable, Sendable {
    case pending, approved, denied, dispatched, unknown, verified, failed
}

public struct OperationDetail: Codable, Sendable {
    public let id: UUID
    public let action: ProjectAction
    public let target: String
    public let environment: OperationEnvironment
    public let status: OperationStatus
    public let fingerprint: String
    public let expires: Date?
    public let reason: String
    public let exitCode: Int32?
    public let sequence: Int
    public let deviceName: String
    public let scriptDigest: String
    public let payloadBytes: Int
    public let changes: String?

    package init(id: UUID, action: ProjectAction, target: String, environment: OperationEnvironment,
                 status: OperationStatus, fingerprint: String, expires: Date?, reason: String, exitCode: Int32?,
                 sequence: Int, deviceName: String, scriptDigest: String, payloadBytes: Int, changes: String?) {
        self.id = id
        self.action = action
        self.target = target
        self.environment = environment
        self.status = status
        self.fingerprint = fingerprint
        self.expires = expires
        self.reason = reason
        self.exitCode = exitCode
        self.sequence = sequence
        self.deviceName = deviceName
        self.scriptDigest = scriptDigest
        self.payloadBytes = payloadBytes
        self.changes = changes
    }
}

/// A read-only projection of the frozen plan and its receipt prefix. No
/// approval fingerprints, targets, paths or command output travel with it.
public struct OperationPlan: Codable, Equatable, Sendable {
    public struct Step: Codable, Equatable, Sendable, Identifiable {
        public let id: UUID
        public let action: ProjectAction
        /// Nil means that the host has not recorded an operation for this step.
        public let status: OperationStatus?

        /// Only a verified validation step can carry a process status.
        /// Retained independently of the short-lived output excerpt.
        package let exitCode: Int32?

        package init(id: UUID, action: ProjectAction, status: OperationStatus?, exitCode: Int32? = nil) {
            self.exitCode = action == .validate && status == .verified ? exitCode : nil
            self.id = id
            self.action = action
            self.status = status
        }
    }

    public let workspaceID: UUID
    public let taskID: UUID
    public let chatID: UUID
    public let originMessageID: UUID
    public let attemptID: UUID?
    public let sequence: Int
    public let status: WorkStatus
    public let steps: [Step]
    /// A display hint only. Older hosts omit it. This grants no retry.
    package var finalReplyLimited: Bool?

    package init(event: TaskProgress, steps: [Step]) {
        workspaceID = event.workspaceID
        taskID = event.taskID
        chatID = event.chatID
        originMessageID = event.originMessageID
        attemptID = event.attemptID
        sequence = event.sequence
        status = event.status
        self.steps = steps
    }
}

public struct OperationDetails: Codable, Sendable {
    public var plan: OperationPlan?
    public let entries: [OperationDetail]
    public let sequence: Int?
    public var componentReview: ComponentJSON?
    package var mapCard: ComponentJSON?
    package var homeEvent: HomeEventReference?
    public var originDevice: UUID?
    public var executionDevice: UUID?
    public var approver: UUID?
    public var serviceApprover: UUID?
    public var decisionStatus: String?
    public init(entries: [OperationDetail], sequence: Int? = nil, componentReview: ComponentJSON? = nil) {
        self.componentReview = componentReview
        self.entries = entries
        self.sequence = sequence
    }
}

public struct OperationDecision: Codable, Sendable {
    public let id: UUID
    public let fingerprint: String
    public let sequence: Int
    public let approve: Bool
    public init(id: UUID, fingerprint: String, sequence: Int, approve: Bool) {
        self.id = id
        self.fingerprint = fingerprint
        self.sequence = sequence
        self.approve = approve
    }
}
