import Foundation

/// Public display metadata. No grant, user text, answer or attempt ownership.
public struct RunSummary: Identifiable, Codable, Sendable {
    // Safe, fixed guidance for a non-resumable local selection. No field,
    // value, or provider error accompanies it across devices.
    package static let reselectForNewMessage = "This one-time selection has ended. Select it again and resend your message."
    package static let reselectModelAndSources = "Choose the model and sources again, then send a new message."

    // Fixed display copy in the existing error field. The run and its call
    // receipt on the host remain the sole record of what happened.
    package static let researchOutcomeUnknown = "The research request started, but the host has no confirmed result. Checking the task won’t resend the question."
    package static let researchNoReport = "No research report could be verified. This task can’t be resumed."

    package var researchFailure: String? {
        guard status == .failed || status == .waiting,
              error == Self.researchOutcomeUnknown || error == Self.researchNoReport else { return nil }
        return error
    }

    public let id: UUID
    public let title: String
    public let chatID: UUID?
    public let inputMessageID: UUID?
    public var modelID: UUID?
    public var hasOperations: Bool?
    /// Editing has its own review and results. Mixed runs also have an
    /// independently authorized check or component review to display.
    package var hasOperationDetails: Bool?
    /// Nil for legacy or non-edit runs. True means the host paused this
    /// edit for a decision. Neither value asserts any actual file changes.
    package var projectEditReview: Bool?
    /// Historical guidance only. Always refresh the folder grant before acting.
    public var projectEditAccessNeeded: Bool?
    /// A prior task in this chat, never a file name, result or capability.
    package var projectEditHistory: UUID?
    package var followUpAttemptID: UUID?
    /// Optional composer restriction, never an authorization. Older hosts
    /// omit this and validate follow-ups on submission as before.
    package var chatBrowse: Bool?
    package var agentWeb: Bool?
    package var agentTerminal: Bool?
    /// Enables the host's review monitor. Grants no action by itself.
    package var agentActionReview: Bool?
    /// Only a complete host ledger can confirm that a reviewed team turn
    /// finished without dispatching a child. Absence proves nothing.
    package var noSubtasksDispatched: Bool?
    /// Display-only outcome of an interrupted host step. Never a permission.
    package enum HostRecovery: String, Codable, Sendable {
        case approvalExpired, resultUnknown, receiptSaved
    }
    package var hostRecovery: HostRecovery?
    package var hostExitCode: Int32?
    package var followUpModes: [ChatFollowUpMode]?
    /// A waiting pre-authorization reply cannot be resumed by changing its model.
    /// Older hosts omit this display hint. It never authorizes another attempt.
    package var reselectForNewMessage: Bool?
    public var status: WorkStatus
    public var error: String?
    public let createdAt: Date
    public var updatedAt: Date
    public let isChatReply: Bool

    public init(title: String, chatID: UUID?, modelID: UUID? = nil, now: Date = .now, id: UUID = UUID(),
                inputMessageID: UUID? = nil) {
        self.id = id
        self.title = title
        self.chatID = chatID
        self.inputMessageID = inputMessageID
        self.modelID = modelID
        self.status = .queued
        self.createdAt = now
        self.updatedAt = now
        self.isChatReply = chatID != nil
    }

    enum Keys: String, CodingKey {
        case id, title, chatID = "threadID", inputMessageID, modelID, hasOperations, status, error, createdAt, updatedAt, kind
        case projectEditAccessNeeded, projectEditReview, hasOperationDetails, projectEditHistory
        case followUpAttemptID, followUpModes, agentWeb, agentTerminal, agentActionReview, chatBrowse
        case reselectForNewMessage, hostRecovery, hostExitCode, noSubtasksDispatched
        case parentID, scheduledAt, scheduleID, computerObservationID, toolkitGrant, toolkitMailGrant, toolkitReceipt
        case toolkitLocalSelection, toolkitMailSuggestion, toolkitSuggestion, toolkitSuggestionMessageID
        case toolkitLocalDeviceID, sharedMemories
    }

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: Keys.self)
        id = try box.decode(UUID.self, forKey: .id)
        title = try box.decode(String.self, forKey: .title)
        chatID = try box.decodeIfPresent(UUID.self, forKey: .chatID)
        inputMessageID = try box.decodeIfPresent(UUID.self, forKey: .inputMessageID)
        projectEditHistory = try box.decodeIfPresent(UUID.self, forKey: .projectEditHistory)
        followUpAttemptID = try box.decodeIfPresent(UUID.self, forKey: .followUpAttemptID)
        chatBrowse = try box.decodeIfPresent(Bool.self, forKey: .chatBrowse)
        agentWeb = try box.decodeIfPresent(Bool.self, forKey: .agentWeb)
        agentTerminal = try box.decodeIfPresent(Bool.self, forKey: .agentTerminal)
        agentActionReview = try box.decodeIfPresent(Bool.self, forKey: .agentActionReview)
        hostRecovery = try box.decodeIfPresent(HostRecovery.self, forKey: .hostRecovery)
        hostExitCode = try box.decodeIfPresent(Int32.self, forKey: .hostExitCode)
        followUpModes = try box.decodeIfPresent([ChatFollowUpMode].self, forKey: .followUpModes)
        reselectForNewMessage = try box.decodeIfPresent(Bool.self, forKey: .reselectForNewMessage)
        projectEditReview = try box.decodeIfPresent(Bool.self, forKey: .projectEditReview)
        projectEditAccessNeeded = try box.decodeIfPresent(Bool.self, forKey: .projectEditAccessNeeded)
        hasOperations = try box.decodeIfPresent(Bool.self, forKey: .hasOperations)
        hasOperationDetails = try box.decodeIfPresent(Bool.self, forKey: .hasOperationDetails)
        modelID = try box.decodeIfPresent(UUID.self, forKey: .modelID)
        status = try box.decode(WorkStatus.self, forKey: .status)
        error = try box.decodeIfPresent(String.self, forKey: .error)
        createdAt = try box.decode(Date.self, forKey: .createdAt)
        updatedAt = try box.decode(Date.self, forKey: .updatedAt)
        let retired: [Keys] = [.parentID, .scheduleID, .scheduledAt, .computerObservationID, .toolkitGrant,
            .toolkitMailGrant, .toolkitReceipt, .toolkitLocalSelection, .toolkitMailSuggestion, .toolkitSuggestion,
            .toolkitSuggestionMessageID, .toolkitLocalDeviceID]
        let legacy = try retired.contains { key in
            guard box.contains(key) else { return false }
            return try !box.decodeNil(forKey: key)
        }
        let shared = try box.decodeIfPresent([LegacyWorkspaceValue].self, forKey: .sharedMemories)
        let kind = try box.decode(String.self, forKey: .kind)
        isChatReply = chatID != nil && kind == "conversation" && !legacy && shared?.isEmpty != false &&
            status != .scheduled && status != .waitingApproval
        if isChatReply, status == .completed, inputMessageID != nil,
           try box.decodeIfPresent(Bool.self, forKey: .noSubtasksDispatched) == true {
            noSubtasksDispatched = true
        }
    }

    public func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: Keys.self)
        try box.encode(id, forKey: .id)
        try box.encode(title, forKey: .title)
        try box.encodeIfPresent(chatID, forKey: .chatID)
        try box.encodeIfPresent(inputMessageID, forKey: .inputMessageID)
        try box.encodeIfPresent(projectEditHistory, forKey: .projectEditHistory)
        try box.encodeIfPresent(followUpAttemptID, forKey: .followUpAttemptID)
        try box.encodeIfPresent(chatBrowse, forKey: .chatBrowse)
        try box.encodeIfPresent(agentWeb, forKey: .agentWeb)
        try box.encodeIfPresent(agentTerminal, forKey: .agentTerminal)
        try box.encodeIfPresent(agentActionReview, forKey: .agentActionReview)
        if isChatReply, status == .completed, inputMessageID != nil, noSubtasksDispatched == true {
            try box.encode(true, forKey: .noSubtasksDispatched)
        }
        try box.encodeIfPresent(hostRecovery, forKey: .hostRecovery)
        try box.encodeIfPresent(hostExitCode, forKey: .hostExitCode)
        try box.encodeIfPresent(followUpModes, forKey: .followUpModes)
        try box.encodeIfPresent(reselectForNewMessage, forKey: .reselectForNewMessage)
        try box.encodeIfPresent(projectEditReview, forKey: .projectEditReview)
        try box.encodeIfPresent(projectEditAccessNeeded, forKey: .projectEditAccessNeeded)
        try box.encodeIfPresent(hasOperations, forKey: .hasOperations)
        try box.encodeIfPresent(hasOperationDetails, forKey: .hasOperationDetails)
        try box.encodeIfPresent(modelID, forKey: .modelID)
        try box.encode(status, forKey: .status)
        try box.encodeIfPresent(error, forKey: .error)
        try box.encode(createdAt, forKey: .createdAt)
        try box.encode(updatedAt, forKey: .updatedAt)
        try box.encode(isChatReply ? "conversation" : "analysis", forKey: .kind)
    }
}

/// v1 readers require instruction and approvedCloud even on a body-free delta.
/// Only the authorized full snapshot supplies a message index.
struct V1ReplyProjection: Encodable {
    let summary: RunSummary
    var input: Message?
    var output: Message?

    enum Keys: String, CodingKey { case instruction, approvedCloud, result }

    func encode(to encoder: Encoder) throws {
        try summary.encode(to: encoder)
        var fields = encoder.container(keyedBy: Keys.self)
        try fields.encode(false, forKey: .approvedCloud)
        let text = input?.role == .user && input?.id == summary.inputMessageID ? input?.text : nil
        try fields.encode(text ?? "", forKey: .instruction)
        if summary.status == .completed, output?.id == summary.id, output?.role == .assistant {
            try fields.encodeIfPresent(output?.text, forKey: .result)
        }
    }
}
