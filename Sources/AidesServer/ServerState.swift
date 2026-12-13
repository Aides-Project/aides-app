import AidesCore
import Foundation

struct PendingChatAttachments: Codable, Sendable {
    static let maximumPendingMessages = 16

    let deviceID: UUID
    let files: [ChatFileAttachment]
}

struct ServerState: Codable, Sendable {
    var schemaVersion = 2
    @StoredApplication var app = AppState()
    var runs: [Run] = []
    var legacy = LegacyArchive()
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
    // Legacy replies have no context request. Never synthesize grants for them.
    var legacyAttempts: [UUID: UUID]?
    var pendingChatAttachments: [UUID: PendingChatAttachments]?
    // Legacy connections fall back to per-model key files until their key is replaced.
    var cloudCredentialIDs: [UUID: UUID]?

    func containsUserData(ignoringLocalDevice deviceID: UUID?) -> Bool {
        let hasWorkspaceContent = refinementModelID != nil || disabledMemory?.isEmpty == false ||
            !context.isEmpty || !app.areas.isEmpty || app.chats.contains { !isEmptySecretary($0) } ||
            !app.projects.isEmpty || !runs.isEmpty ||
            !app.models.isEmpty || app.chatGPTAccount != nil || app.cloudConnections?.isEmpty == false ||
            legacy.hasContent ||
            app.settings.defaultModelID != nil || app.settings.reviewModelID != nil ||
            !app.settings.preference.isEmpty || app.settings.preferenceRevision != 0 || app.metrics.requests != 0
        let hasPairingsOrActivity = app.devices.contains { $0.id != deviceID } ||
            tokenOwners.values.contains { $0 != deviceID } || pendingChatAttachments?.isEmpty == false ||
            cloudCredentialIDs?.isEmpty == false
        return installed?.isEmpty == false || bindings?.isEmpty == false || documents?.isEmpty == false ||
            hasWorkspaceContent || hasPairingsOrActivity
    }

    var chatState: AppState {
        var chat = app
        chat.areas = app.areas
        chat.projects = app.projects.map(\.forWorkspaceClient)
        chat.tasks = runs.map { $0.summary() }
        return chat
    }

    mutating func recoverChatQueue() {
        for index in runs.indices where runs[index].status == .running {
            runs[index].status = .waiting
            runs[index].error = "The server stopped during this reply. Try again to continue."
            runs[index].updatedAt = .now
        }
    }

    private func isEmptySecretary(_ chat: Chat) -> Bool {
        chat.hasLegacySecretaryTitle && chat.projectID == nil &&
            chat.messages.isEmpty && chat.modelID == nil && chat.archivedAt == nil && chat.report == nil &&
            !runs.contains { $0.chatID == chat.id } && !legacy.references(chat.id)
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
        for index in runs.indices where affected.contains(runs[index].id) && !runs[index].status.isTerminal {
            if runs[index].status == .running { running.append(runs[index].id) }
            runs[index].status = .cancelled
            runs[index].updatedAt = .now
            runs[index].error = "The device that attached these files was revoked."
        }
        return running
    }

    mutating func revise() {
        app.revision += 1
    }
}
