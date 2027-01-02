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

public struct Message: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    private let body: String
    public let role: MessageRole
    public let createdAt: Date

    public let notificationKind: NotificationKind?
    public let attachments: [ChatAttachmentLabel]?

    // The ordinary wire field always holds the durable placeholder. Older
    // clients that cannot expire a temporary answer never render it.
    private enum CodingKeys: String, CodingKey {
        case id, body = "text", role, createdAt, notificationKind, attachments, privateReply
        case richContent = "presentation"
        case handoff, turnIdentity
    }
    private struct PrivateReply: Codable, Equatable, Sendable {
        let text: String
        let expires: Date
    }
    private var privateReply: PrivateReply?

    private var richContent: MessagePresentation?
    package var handoff: HandoffNotice?
    package var turnIdentity: ChatTurnIdentity?

    public var presentation: MessagePresentation? {
        get { richContent }
        set {
            guard let checked = newValue?.validated, privateReply == nil,
                  role == .assistant || (role == .user && checked.matchesSnapshots(attachments)),
                  !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                richContent = nil
                return
            }
            richContent = checked
        }
    }

    public var text: String {
        guard role == .assistant, let privateReply, privateReply.expires > .now else { return body }
        return privateReply.text
    }

    package var privateReplyExpiry: Date? { privateReply?.expires }

    package func displaying(_ text: String, until expiry: Date) -> Self {
        var projection = self
        if role == .assistant {
            projection.richContent = nil
            projection.turnIdentity = nil
            projection.privateReply = PrivateReply(text: text, expires: expiry)
        }
        return projection
    }

    package mutating func discardPrivateReply() { privateReply = nil }

    public init(
        _ text: String, role: MessageRole, now: Date = .now,
        notificationKind: NotificationKind? = nil,
        attachments: [ChatAttachmentLabel]? = nil, id: UUID = UUID(),
        presentation: MessagePresentation? = nil
    ) {
        self.id = id
        body = text
        self.role = role
        createdAt = now
        self.notificationKind = notificationKind
        self.attachments = attachments
        self.presentation = presentation
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        body = try c.decode(String.self, forKey: .body)
        role = try c.decode(MessageRole.self, forKey: .role)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        notificationKind = try c.decodeIfPresent(NotificationKind.self, forKey: .notificationKind)
        attachments = try c.decodeIfPresent([ChatAttachmentLabel].self, forKey: .attachments)
        guard decoder.userInfo[.legacyChatProjection] as? Bool != true else { return }
        privateReply = try c.decodeIfPresent(PrivateReply.self, forKey: .privateReply)
        handoff = try? c.decodeIfPresent(HandoffNotice.self, forKey: .handoff)
        // A host must opt in on this very response. Ordinary stored-message
        // decoding (including import and recovery) drops any wire identity.
        if decoder.userInfo[.negotiatedChatTurn] as? Bool == true,
           role == .assistant, privateReply == nil, handoff == nil,
           let turn = try? c.decode(ChatTurnIdentity.self, forKey: .turnIdentity),
           turn.taskID == id, turn.originMessageID != id {
            turnIdentity = turn
        }
        // The optional projection must never break an older chat, workspace
        // restore, or sync page. The durable body remains authoritative.
        if role != .system, privateReply == nil, c.contains(.richContent) {
            presentation = try? c.decode(MessagePresentation.self, forKey: .richContent)
        }
    }
}

public struct ReplyPreview: Codable, Identifiable, Sendable {
    public let id: UUID
    public let ownerAttemptID: UUID?
    public let streamGeneration: Int?
    /// Highest main-task amendment incorporated by this draft.
    public let steeringSequence: Int?
    public let attemptID: UUID
    public let chatID: UUID
    public let originMessageID: UUID
    public let text: String

    private enum CodingKeys: String, CodingKey {
        case id, attemptID, ownerAttemptID, streamGeneration, steeringSequence, chatID = "threadID", originMessageID, text
    }

    public init(id: UUID, attemptID: UUID, chatID: UUID, originMessageID: UUID, text: String,
                ownerAttemptID: UUID? = nil, streamGeneration: Int? = nil, steeringSequence: Int? = nil) {
        self.ownerAttemptID = ownerAttemptID
        self.streamGeneration = streamGeneration
        self.steeringSequence = steeringSequence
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
    // Only the host setup action issues this identity. Ordinary task chats
    // (including old Secretary rooms) never derive it from a display title.
    package private(set) var aideGreetingID: UUID?
    package var isAide: Bool { aideGreetingID != nil }

    package static func aide(name: String, modelID: UUID, greeting: String) -> Chat {
        var chat = Chat(title: name, role: .task)
        let opening = Message(greeting, role: .assistant)
        chat.aideGreetingID = opening.id
        chat.modelID = modelID
        chat.messages = [opening]
        return chat
    }
    public var role: ChatRole
    public let projectID: UUID?
    public var areaID: UUID?
    public var messages: [Message]
    public var modelID: UUID?
    public var archivedAt: Date?
    public var report: String?
    public var approval: ApprovalSetting?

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

    package mutating func disableAutomaticTitle() { awaitsAutomaticTitle = nil }

    public mutating func applyAutomaticTitle(_ title: String, firstMessageID: UUID) {
        guard !isAide, awaitsAutomaticTitle == true, archivedAt == nil,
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
    public var checkBinding: CheckBinding?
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
    package var supportsExtendedAreaAppearance = false
    /// Advertised only by the serving process, never inferred from a draft.
    package var supportsLocalSolo = false
    package var supportsAide = false
    package var aideChat: Chat? { chats.first(where: \.isAide) }
    /// Only v3 advertises default tool discovery. Older queued inputs
    /// carry a different ceiling even when their visible text is identical.
    package static let currentInputPolicy = 4
    package var inputPolicyVersion: Int?
    package var supportsChatFollowUps = false
    package var chatFollowUps: [ChatFollowUp] = []
    private var storedAreas: [Area]? = []

    public var areas: [Area] {
        get { storedAreas ?? [] }
        set { storedAreas = newValue }
    }

    public var tasks: [RunSummary] = []
    public var models: [ModelProfile] = []
    public var chatGPTAccount: String?
    public var cloudConnections: [CloudConnection]?
    public var devices: [PairedDevice] = []
    public var settings = PreferenceSettings()
    public var metrics = UsageMetrics()

    // Preserve the stored and API field names used by previously released clients.
    private enum CodingKeys: String, CodingKey {
        case revision, chats = "threads", projects, storedAreas = "areas", tasks, models, chatGPTAccount
        case cloudConnections, devices, settings, metrics, schedules, supportsExtendedAreaAppearance
        case supportsChatFollowUps, chatFollowUps, supportsLocalSolo, inputPolicyVersion, supportsAide
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        revision = try box.decode(Int.self, forKey: .revision)
        chats = try box.decode([Chat].self, forKey: .chats)
        projects = try box.decode([Project].self, forKey: .projects)
        supportsExtendedAreaAppearance = try box.decodeIfPresent(Bool.self, forKey: .supportsExtendedAreaAppearance) ?? false
        inputPolicyVersion = try box.decodeIfPresent(Int.self, forKey: .inputPolicyVersion)
        supportsAide = try box.decodeIfPresent(Bool.self, forKey: .supportsAide) ?? false
        supportsLocalSolo = try box.decodeIfPresent(Bool.self, forKey: .supportsLocalSolo) ?? false
        supportsChatFollowUps = try box.decodeIfPresent(Bool.self, forKey: .supportsChatFollowUps) ?? false
        chatFollowUps = try box.decodeIfPresent([ChatFollowUp].self, forKey: .chatFollowUps) ?? []
        storedAreas = try box.decodeIfPresent([Area].self, forKey: .storedAreas)
        tasks = try box.decodeIfPresent([RunSummary].self, forKey: .tasks) ?? []
        models = try box.decode([ModelProfile].self, forKey: .models)
        chatGPTAccount = try box.decodeIfPresent(String.self, forKey: .chatGPTAccount)
        cloudConnections = try box.decodeIfPresent([CloudConnection].self, forKey: .cloudConnections)
        devices = try box.decode([PairedDevice].self, forKey: .devices)
        settings = try box.decode(PreferenceSettings.self, forKey: .settings)
        metrics = try box.decode(UsageMetrics.self, forKey: .metrics)
    }

    public func encode(to encoder: Encoder) throws {
        try encodeFields(to: encoder, includingClient: true)
    }

    package func encodeFields(to encoder: Encoder, includingClient: Bool) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encode(revision, forKey: .revision)
        try box.encode(chats, forKey: .chats)
        try box.encode(projects, forKey: .projects)
        try box.encodeIfPresent(storedAreas, forKey: .storedAreas)
        try box.encode(models, forKey: .models)
        try box.encodeIfPresent(chatGPTAccount, forKey: .chatGPTAccount)
        try box.encodeIfPresent(cloudConnections, forKey: .cloudConnections)
        try box.encode(devices, forKey: .devices)
        try box.encode(settings, forKey: .settings)
        try box.encode(metrics, forKey: .metrics)
        guard includingClient else { return }
        if supportsExtendedAreaAppearance { try box.encode(true, forKey: .supportsExtendedAreaAppearance) }
        try box.encodeIfPresent(inputPolicyVersion, forKey: .inputPolicyVersion)
        if supportsAide { try box.encode(true, forKey: .supportsAide) }
        if supportsLocalSolo { try box.encode(true, forKey: .supportsLocalSolo) }
        if supportsChatFollowUps {
            try box.encode(true, forKey: .supportsChatFollowUps)
            if !chatFollowUps.isEmpty { try box.encode(chatFollowUps, forKey: .chatFollowUps) }
        }

        // Only the messages in this authorized snapshot may supply v1 bodies.
        var index = [UUID: [UUID: Message]]()
        for chat in chats where !tasks.isEmpty {
            index[chat.id] = Dictionary(chat.messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        try box.encode(tasks.map { task in
            let messages = task.chatID.flatMap { index[$0] }
            return V1ReplyProjection(summary: task, input: task.inputMessageID.flatMap { messages?[$0] },
                                     output: messages?[task.id])
        }, forKey: .tasks)
        try box.encode([Int](), forKey: .schedules)
    }
}
