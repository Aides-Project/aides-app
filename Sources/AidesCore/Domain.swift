import Foundation

public enum ChatRole: String, Codable, Sendable {
    case secretary, area, project, task
}

public enum MessageRole: String, Codable, Sendable {
    case user, assistant, system
}

public enum NotificationKind: String, Codable, Sendable {
    case reminder, sourceUpdate
}

public struct Message: Codable, Identifiable, Sendable {
    public let id: UUID
    public let text: String
    public let role: MessageRole
    public let createdAt: Date

    public let scheduleSuggestion: ScheduleSuggestion?
    private let toolkitSuggestion: LegacyWorkspaceValue?
    private let toolkitMailSuggestion: LegacyWorkspaceValue?
    public let notificationKind: NotificationKind?
    public let hasComputerObservation: Bool?
    public let attachments: [ChatAttachmentLabel]?

    public init(
        _ text: String, role: MessageRole, now: Date = .now,
        scheduleSuggestion: ScheduleSuggestion? = nil, notificationKind: NotificationKind? = nil,
        hasComputerObservation: Bool? = nil, attachments: [ChatAttachmentLabel]? = nil, id: UUID = UUID()
    ) {
        self.id = id
        self.text = text
        self.role = role
        createdAt = now
        self.scheduleSuggestion = scheduleSuggestion
        toolkitSuggestion = nil
        toolkitMailSuggestion = nil
        self.notificationKind = notificationKind
        self.hasComputerObservation = hasComputerObservation
        self.attachments = attachments
    }

    public var forChatClient: Message {
        guard scheduleSuggestion != nil || toolkitSuggestion != nil || toolkitMailSuggestion != nil ||
                hasComputerObservation != nil else { return self }
        return Message(text, role: role, now: createdAt, notificationKind: notificationKind,
                       attachments: attachments, id: id)
    }
}

public struct ReplyPreview: Codable, Identifiable, Sendable {
    public let id: UUID
    public let ownerAttemptID: UUID?
    public let streamGeneration: Int?
    public let attemptID: UUID
    public let chatID: UUID
    public let originMessageID: UUID
    public let text: String

    private enum CodingKeys: String, CodingKey {
        case id, attemptID, ownerAttemptID, streamGeneration, chatID = "threadID", originMessageID, text
    }

    public init(id: UUID, attemptID: UUID, chatID: UUID, originMessageID: UUID, text: String,
                ownerAttemptID: UUID? = nil, streamGeneration: Int? = nil) {
        self.ownerAttemptID = ownerAttemptID
        self.streamGeneration = streamGeneration
        self.id = id
        self.attemptID = attemptID
        self.chatID = chatID
        self.originMessageID = originMessageID
        self.text = text
    }
}

public struct ReplyPreviewUpdate: Codable, Sendable {
    public let preview: ReplyPreview?

    public init(preview: ReplyPreview?) {
        self.preview = preview
    }
}

public struct Chat: Codable, Identifiable, Sendable {
    public let id: UUID
    public private(set) var title: String
    public private(set) var awaitsAutomaticTitle: Bool?
    public var role: ChatRole
    public let projectID: UUID?
    public var areaID: UUID?
    public var messages: [Message]
    public var modelID: UUID?
    public var archivedAt: Date?
    public var report: String?

    public init(
        title: String, role: ChatRole, projectID: UUID? = nil, areaID: UUID? = nil, id: UUID = UUID(),
        awaitsAutomaticTitle: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.awaitsAutomaticTitle = awaitsAutomaticTitle
        self.role = role
        self.projectID = projectID
        self.areaID = areaID
        messages = []
    }

    public mutating func applyAutomaticTitle(_ title: String, firstMessageID: UUID) {
        guard awaitsAutomaticTitle == true, archivedAt == nil,
              messages.first(where: { $0.role == .user })?.id == firstMessageID else { return }
        self.title = title
        awaitsAutomaticTitle = nil
    }

    public var hasLegacySecretaryTitle: Bool {
        role == .secretary && (title == "Secretary" || title == "秘书")
    }

    public mutating func retireSecretary() {
        guard role == .secretary else { return }
        if hasLegacySecretaryTitle { title = "Chat" }
        role = .task
    }
}

public struct Project: Codable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let directory: String?
    public let createdAt: Date
    public var watching: Bool?
    public var areaID: UUID?

    public init(
        name: String, directory: String? = nil, now: Date = .now, areaID: UUID? = nil, id: UUID = UUID()
    ) {
        self.id = id
        self.name = name
        self.directory = directory
        self.areaID = areaID
        createdAt = now
    }

    // Preserve the old path on disk without exposing it to paired clients.
    public var forWorkspaceClient: Project {
        Project(name: name, now: createdAt, areaID: areaID, id: id)
    }
}

public enum WorkStatus: String, Codable, Sendable {
    case queued, scheduled, running, waitingApproval, waiting, completed, failed, cancelled

    public var isTerminal: Bool {
        self == .completed || self == .failed || self == .cancelled
    }
}

public enum WorkKind: String, Codable, Sendable {
    case chat = "conversation"
    case analysis, reminder, review, codeProposal
    // Retain the serialized kind for historical records from older builds.
    case retiredMail = "mail"
}

public struct WorkItem: Codable, Identifiable, Sendable {
    public let id: UUID
    public let title: String
    public let chatID: UUID?
    public let projectID: UUID?
    public var modelID: UUID?
    public var cloudCredentialRevision: Int?
    public var cloudPreferenceRevision: Int?
    public let kind: WorkKind
    public let parentID: UUID?
    public let scheduleID: UUID?
    public let instruction: String
    public var approvedCloud: Bool
    public var sharedMemories: [MemoryRecord]?
    public var computerObservationID: UUID?
    private var toolkitGrant: LegacyWorkspaceValue?
    private var toolkitMailGrant: LegacyWorkspaceValue?
    private var toolkitMailSuggestion: LegacyWorkspaceValue?
    private var toolkitReceipt: LegacyWorkspaceValue?
    private var toolkitLocalSelection: LegacyWorkspaceValue?
    private var toolkitLocalDeviceID: LegacyWorkspaceValue?
    private var toolkitSuggestion: LegacyWorkspaceValue?
    private var toolkitSuggestionMessageID: LegacyWorkspaceValue?
    public var status: WorkStatus
    public var scheduledAt: Date?
    public var result: String?
    public var error: String?
    public let createdAt: Date
    public var updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, title, chatID = "threadID", projectID, modelID, cloudCredentialRevision, cloudPreferenceRevision, kind
        case parentID, scheduleID, instruction, approvedCloud, sharedMemories, computerObservationID
        case toolkitGrant, toolkitMailGrant, toolkitMailSuggestion, toolkitReceipt, toolkitLocalSelection
        case toolkitLocalDeviceID, toolkitSuggestion, toolkitSuggestionMessageID
        case status, scheduledAt, result, error, createdAt, updatedAt
    }

    public var isChatReply: Bool {
        kind == .chat && chatID != nil && parentID == nil && scheduleID == nil && scheduledAt == nil &&
            computerObservationID == nil && toolkitGrant == nil && toolkitMailGrant == nil &&
            toolkitReceipt == nil && toolkitLocalSelection == nil && sharedMemories?.isEmpty != false
    }

    public init(
        title: String, instruction: String? = nil, chatID: UUID? = nil, projectID: UUID? = nil,
        modelID: UUID? = nil, kind: WorkKind = .analysis, parentID: UUID? = nil,
        scheduleID: UUID? = nil, approvedCloud: Bool = false, scheduledAt: Date? = nil, now: Date = .now,
        id: UUID = UUID()
    ) {
        self.id = id
        self.title = title
        self.instruction = instruction ?? title
        self.chatID = chatID
        self.projectID = projectID
        self.modelID = modelID
        self.kind = kind
        self.parentID = parentID
        self.scheduleID = scheduleID
        self.approvedCloud = approvedCloud
        self.scheduledAt = scheduledAt
        status = scheduledAt.map { $0 > now } == true ? .scheduled : .queued
        createdAt = now
        updatedAt = now
    }
}

public enum ProviderKind: String, Codable, Sendable {
    case mlx, ollama, openAI, chatGPT, claude, codex, claudeCode, mock
    case xAI, gemini, deepSeek, qwen, miniMax

    public var isLocal: Bool {
        self == .mlx || self == .ollama || self == .mock
    }

    public var needsAPIKey: Bool {
        !isLocal && self != .chatGPT && !isLegacyCLI
    }

    public var isLegacyCLI: Bool { self == .codex || self == .claudeCode }

    public var supportsChat: Bool {
        !isLegacyCLI && self != .ollama
    }
}

public struct ModelProfile: Codable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let kind: ProviderKind
    public let endpoint: String
    public let model: String
    public let connectionID: UUID?
    public var hasCredential: Bool
    public var supportsVision: Bool?
    public var downloadAvailable: Bool?
    public var contextLength: Int?
    public var keepLoaded: Bool?

    public var needsMLXReplacement: Bool { kind == .ollama }
    public var canRun: Bool {
        switch kind {
        case .mlx: downloadAvailable == true
        case .ollama, .codex, .claudeCode: false
        case .mock:
            #if DEBUG
            true
            #else
            false
            #endif
        default: true
        }
    }
    public var supportsLocalReview: Bool { kind == .mlx && canRun }
    public var supportsLocalFiles: Bool {
        #if DEBUG
        if kind == .mock && model == "context-fixture" { return true }
        #endif
        return kind == .mlx && canRun
    }
    public var acceptsLocalImages: Bool { supportsLocalFiles && supportsVision == true }

    public init(
        id: UUID = UUID(), name: String, kind: ProviderKind, endpoint: String, model: String,
        hasCredential: Bool = false, connectionID: UUID? = nil,
        supportsVision: Bool? = nil, downloadAvailable: Bool? = nil,
        contextLength: Int? = nil, keepLoaded: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.endpoint = endpoint
        self.model = model
        self.connectionID = connectionID
        self.hasCredential = hasCredential
        self.supportsVision = supportsVision
        self.downloadAvailable = downloadAvailable
        self.contextLength = contextLength
        self.keepLoaded = keepLoaded
    }
}

public struct PairedDevice: Codable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let createdAt: Date

    public init(name: String, now: Date = .now) {
        id = UUID()
        self.name = name
        createdAt = now
    }
}

public struct PreferenceSettings: Codable, Sendable {
    public var defaultModelID: UUID?
    public var reviewModelID: UUID?
    public var preference: String = ""
    public var preferenceRevision: Int = 0

    public init() {}
}

public struct UsageMetrics: Codable, Sendable {
    public var requests: Int = 0
    public var inputTokens: Int = 0
    public var outputTokens: Int = 0
    public var storageBytes: Int = 0
    public var networkBytes: Int = 0
    public var processMemoryBytes: Int = 0

    public init() {}
}

public struct AppState: Codable, Sendable {
    public var revision: Int = 0
    public var chats: [Chat] = []
    public var projects: [Project] = []
    private var storedAreas: [Area]? = []

    public var areas: [Area] {
        get { storedAreas ?? [] }
        set { storedAreas = newValue }
    }

    public var tasks: [WorkItem] = []
    public var models: [ModelProfile] = []
    public var chatGPTAccount: String?
    public var cloudConnections: [CloudConnection]?
    public var devices: [PairedDevice] = []
    public var settings = PreferenceSettings()
    public var metrics = UsageMetrics()
    public var schedules: [WorkSchedule] = []

    // Preserve the stored and API field names used by previously released clients.
    private enum CodingKeys: String, CodingKey {
        case revision, chats = "threads", projects, storedAreas = "areas", tasks, models, chatGPTAccount
        case cloudConnections, devices, settings, metrics, schedules
    }

    public init() {}
}
