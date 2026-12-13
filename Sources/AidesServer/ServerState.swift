import AidesCore
import Foundation

struct PendingChatAttachments: Codable, Sendable {
    static let maximumPendingMessages = 16

    let deviceID: UUID
    let files: [ChatFileAttachment]
}

struct ServerState: Codable, Sendable {
    var app = AppState()
    var workspaceID: UUID?
    var installed: [String: InstalledComponent]?
    var bindings: [ComponentBinding]?
    var documents: [LibraryDocument]?
    var refinementModelID: UUID?
    var refinementEpoch: UUID?
    var automaticEpochs: [ContextScope: UUID]?
    var disabledMemory: Set<ContextScope>?
    var contextRevision: Int?
    @PrivateRows var context = ContextRows()
    var tokenOwners: [String: UUID] = [:]
    var memory: [MemoryRecord] = []
    var replyMessages: [UUID: UUID] = [:]
    // Legacy replies have no context request. Never synthesize grants for them.
    var legacyAttempts: [UUID: UUID]?
    var pendingChatAttachments: [UUID: PendingChatAttachments]?
    private var watchedProjects: LegacyWorkspaceValue?
    private var proposals: LegacyWorkspaceValue?
    private var deviceFiles: LegacyWorkspaceValue?
    private var computerRuns: LegacyWorkspaceValue?
    private var toolkitAudit: LegacyWorkspaceValue?
    private var toolkitGitHubWrites: LegacyWorkspaceValue?
    private var toolkitGitHubRetiredWriteIDs: LegacyWorkspaceValue?
    private var toolkitFeeds: LegacyWorkspaceValue?
    private var toolkitCommandRuns: LegacyWorkspaceValue?
    private var toolkitMailWatches: LegacyWorkspaceValue?
    private var toolkitMailArchives: LegacyWorkspaceValue?
    private var toolkitMailRetiredArchiveIDs: LegacyWorkspaceValue?
    private var toolkitMailDrafts: LegacyWorkspaceValue?
    private var toolkitMailRetiredDraftIDs: LegacyWorkspaceValue?
    private var acceptedScheduleSuggestions: LegacyWorkspaceValue?
    // Legacy connections fall back to per-model key files until their key is replaced.
    var cloudCredentialIDs: [UUID: UUID]?

    func containsUserData(ignoringLocalDevice deviceID: UUID?) -> Bool {
        let hasWorkspaceContent = refinementModelID != nil || disabledMemory?.isEmpty == false ||
            !context.isEmpty || !app.areas.isEmpty || app.chats.contains { !isEmptySecretary($0) } ||
            !app.projects.isEmpty || !app.tasks.isEmpty ||
            !app.models.isEmpty || app.chatGPTAccount != nil || app.cloudConnections?.isEmpty == false ||
            !app.schedules.isEmpty || !memory.isEmpty || !replyMessages.isEmpty ||
            app.settings.defaultModelID != nil || app.settings.reviewModelID != nil ||
            !app.settings.preference.isEmpty || app.settings.preferenceRevision != 0 || app.metrics.requests != 0
        let hasPairingsOrActivity = app.devices.contains { $0.id != deviceID } ||
            tokenOwners.values.contains { $0 != deviceID } || pendingChatAttachments?.isEmpty == false ||
            cloudCredentialIDs?.isEmpty == false
        let retiredRecords = [
            watchedProjects, proposals, deviceFiles, computerRuns, toolkitAudit, toolkitGitHubWrites,
            toolkitGitHubRetiredWriteIDs, toolkitFeeds, toolkitCommandRuns, toolkitMailWatches,
            toolkitMailArchives, toolkitMailRetiredArchiveIDs, toolkitMailDrafts, toolkitMailRetiredDraftIDs,
            acceptedScheduleSuggestions
        ]
        return installed?.isEmpty == false || bindings?.isEmpty == false || documents?.isEmpty == false ||
            hasWorkspaceContent || hasPairingsOrActivity || retiredRecords.contains { $0?.hasContent == true }
    }

    func isReply(_ item: WorkItem) -> Bool {
        item.isChatReply && replyMessages[item.id] != nil
    }

    var chatState: AppState {
        var chat = app
        chat.areas = app.areas
        chat.projects = app.projects.map(\.forWorkspaceClient)
        chat.schedules = []
        chat.tasks = app.tasks.filter(isReply)
        for index in chat.chats.indices {
            chat.chats[index].messages = chat.chats[index].messages.map(\.forChatClient)
        }
        return chat
    }

    mutating func recoverChatQueue() {
        for index in app.tasks.indices where !app.tasks[index].status.isTerminal {
            let item = app.tasks[index]
            if !isReply(item) {
                app.tasks[index].status = .cancelled
                app.tasks[index].error = "Background tasks and tools were removed."
                app.tasks[index].updatedAt = .now
                discardChatAttachments(for: item.id)
            } else if item.status == .running {
                app.tasks[index].status = .waiting
                app.tasks[index].error = "The server stopped during this reply. Try again to continue."
                app.tasks[index].updatedAt = .now
            }
        }
    }

    private func isEmptySecretary(_ chat: Chat) -> Bool {
        chat.hasLegacySecretaryTitle && chat.projectID == nil &&
            chat.messages.isEmpty && chat.modelID == nil && chat.archivedAt == nil && chat.report == nil &&
            !app.tasks.contains { $0.chatID == chat.id } && !app.schedules.contains { $0.chatID == chat.id } &&
            computerRuns?.hasContent != true
    }

    mutating func retireSecretary() {
        let emptyIDs = Set(app.chats.filter(isEmptySecretary).map(\.id))
        app.chats.removeAll { emptyIDs.contains($0.id) }
        for index in app.chats.indices where app.chats[index].role == .secretary {
            app.chats[index].retireSecretary()
        }
        for index in app.models.indices where app.models[index].kind == .mlx && app.models[index].keepLoaded == true {
            app.models[index].keepLoaded = false
        }
    }

    mutating func discardChatAttachments(for taskID: UUID) {
        pendingChatAttachments?.removeValue(forKey: taskID)
        if pendingChatAttachments?.isEmpty == true { pendingChatAttachments = nil }
    }

    mutating func revokeChatAttachments(from deviceID: UUID) -> [UUID] {
        let affected = Set((pendingChatAttachments ?? [:]).compactMap { taskID, attachments in
            attachments.deviceID == deviceID ? taskID : nil
        }).union(context.requests.values.filter { $0.deviceID == deviceID }.map(\.taskID))
        for taskID in affected { discardChatAttachments(for: taskID) }
        var running: [UUID] = []
        for index in app.tasks.indices where affected.contains(app.tasks[index].id) && !app.tasks[index].status.isTerminal {
            if app.tasks[index].status == .running { running.append(app.tasks[index].id) }
            app.tasks[index].status = .cancelled
            app.tasks[index].updatedAt = .now
            app.tasks[index].error = "The device that attached these files was revoked."
        }
        return running
    }

    mutating func revise() {
        app.revision += 1
    }
}
