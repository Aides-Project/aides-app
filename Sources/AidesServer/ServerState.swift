import AidesCore
import Foundation

struct PendingChatAttachments: Codable, Sendable {
    static let maximumPendingMessages = 16

    let deviceID: UUID
    let files: [ChatFileAttachment]
}

struct ServerState: Codable, Sendable {
    // The row upgrader stops at the legacy baseline. Component restrictions
    // need the complete restored catalog and rule ledger before conversion.
    static let currentSchema = 6
    static let editSchema = 7
    static let componentSchema = 8
    static let componentEditSchema = 9

    static func newWorkspace(id: UUID = UUID()) -> Self {
        var state = Self()
        state.schemaVersion = componentSchema
        state.components.pauseMigrationVersion = 1
        state.workspaceID = id
        state.contextRevision = 0
        return state
    }

    var schemaVersion = Self.currentSchema
    var accounts = WorkspaceAccounts()
    var accountRetirements: [UUID:CJ]?
    var components = ComponentWorkspace()
    @StoredApplication var app = AppState()
    var runs: [Run] = []
    var legacy = LegacyArchive()
    var workspaceID: UUID?
    // Host-only. Neither the signing key nor the delivery ledger belongs in AppState.
    // Digest pins the private row in the same transaction. Old workspaces need no rewrite.
    var detailsGeneration: UUID?
    var botInboxDigest: Data?
    var workspaceSourceKey: Data? = WorkspaceSourceAuth.newKey()
    var handoffs: AreaHandoffStore?
    var oauthDelivery = OAuthDelivery()
    /// Prevent old offers and outstanding actions from surviving an A → B → A host change.
    var hostToolRevision: UUID?
    var devices: DeviceBoard? {
        didSet {
            // Project bookmarks belong to a paired resource owner. Changing
            // its independent chat folder or heartbeat does not revoke them.
            if let previous = oldValue {
                let active = Set((devices?.profiles ?? []).filter { $0.version == 1 }.map(\.id))
                let lost = Set(previous.profiles.map(\.id))
                    .subtracting(active).subtracting([previous.host].compactMap { $0 })
                if !lost.isEmpty {
                    for (id, grant) in editFolders ?? [:] where lost.contains(grant.grantor) && grant.remoteSelection != nil {
                        editRevisions?[id] = UUID()
                        editFolders?[id] = nil
                    }
                    context.resourceChoices = context.resourceChoices.filter {
                        $0.value.purpose != "projectEditFolder" || !lost.contains($0.value.target)
                    }
                }
            }
            // A previous host can still be paired and even become host again.
            // Its unfinished picker requests must not revive on that switch.
            if let prior = oldValue?.host, prior != devices?.host {
                hostToolRevision = UUID()
                // Never revive a grant by rotating the workspace host back.
                for project in editFolders?.keys ?? [:].keys {
                    editRevisions?[project] = UUID()
                }
                editFolders = nil
                context.appleChoices.removeAll()
                context.resourceChoices.removeAll()
                context.resourceHandoffFloor = .now
            }
        }
    }
    @InstalledCatalog var installed: [String: InstalledComponent]? = nil
    var externalCatalog: String?
    var checkFolders: [UUID: ProjectGrant]?
    var editFolders: [UUID: ProjectEditGrant]?
    // A tombstone distinguishes revoked access from pre-edit installations.
    var editRevisions: [UUID: UUID]?
    var bindings: [ComponentBinding]?
    var documents: [LibraryDocument]?
    var homeAgent: HomeAgentLedger?
    var homeEventLinks: [UUID: HomeEventLink]?
    var operationReviewer: OperationReviewerSelection?
    var refinementModelID: UUID?
    var refinementEpoch: UUID?
    var automaticEpochs: [ContextScope: UUID]?
    var disabledMemory: Set<ContextScope>?
    // Zero excludes the pair. Restoring it creates a new admission floor
    // so that a queued request cannot gain a newly included original.
    var contextVisibility: [UUID: Int]?
    var contextRevision: Int?
    @PrivateRows var context = ContextRows()
    // Kept in the transaction's private rows. Neither blob identifiers nor
    // storage metadata belong in AppState, the model trace or the sync log.
    var artifacts: [UUID: ArtifactRecord] {
        get { context.artifacts }
        _modify { yield &context.artifacts }
        set { context.artifacts = newValue }
    }
    var tokenOwners: [String: UUID] = [:]
    // Legacy replies have no context request. Never synthesize grants for them.
    var legacyAttempts: [UUID: UUID]?
    var pendingChatAttachments: [UUID: PendingChatAttachments]?
    // Legacy connections fall back to per-model key files until their key is replaced.
    var cloudCredentialIDs: [UUID: UUID]?

    func containsUserData(ignoringLocalDevice deviceID: UUID?) -> Bool {
        let hasWorkspaceContent = homeAgent?.conversations.isEmpty == false || (homeAgent?.settings.version ?? 0) != 0 ||
            operationReviewer != nil || refinementModelID != nil || disabledMemory?.isEmpty == false ||
            !context.isEmpty || !app.areas.isEmpty || app.chats.contains { !isEmptySecretary($0) } ||
            !app.projects.isEmpty || !runs.isEmpty ||
            !app.models.isEmpty || app.chatGPTAccount != nil || app.cloudConnections?.isEmpty == false ||
            legacy.hasContent || handoffs != nil || botInboxDigest != nil ||
            app.settings.defaultModelID != nil || app.settings.reviewModelID != nil ||
            !app.settings.preference.isEmpty || app.settings.preferenceRevision != 0 || app.metrics.requests != 0
        let hasPairingsOrActivity = app.devices.contains { $0.id != deviceID } ||
            tokenOwners.values.contains { $0 != deviceID } || pendingChatAttachments?.isEmpty == false ||
            cloudCredentialIDs?.isEmpty == false
        return !accounts.identities.isEmpty || accountRetirements?.isEmpty == false ||
            devices?.profiles.contains { $0.grant != nil || $0.folderRequest != nil } == true ||
            devices?.tickets.isEmpty == false || components.hasData || checkFolders?.isEmpty == false || installed?.isEmpty == false || bindings?.isEmpty == false || documents?.isEmpty == false ||
            editFolders?.isEmpty == false || hasWorkspaceContent || hasPairingsOrActivity
    }

    /// Without a known recipient only the compatibility snapshot is safe.
    var chatState: AppState { chatState(for: nil) }

    func chatState(for deviceID: UUID?) -> AppState {
        var chat = app
        chat.supportsExtendedAreaAppearance = true
        chat.supportsLocalSolo = true
        chat.inputPolicyVersion = AppState.currentInputPolicy
        chat.areas = app.areas
        chat.projects = app.projects.map { project in
            var result = project.forWorkspaceClient
            result.checkBinding = checkFolders?[project.id]?.binding
            return result
        }
        chat.supportsChatFollowUps = deviceID.map { id in app.devices.contains { $0.id == id } } == true
        chat.chatFollowUps = []
        let supported = chat.supportsChatFollowUps
        var reviewedTeams: [UUID: Int] = [:]
        chat.tasks = runs.enumerated().map { index, run in
            var summary = runSummary(run)
            if supported, let pin = context.requests[run.id] {
                if run.status == .completed && pin.continuingTeam { reviewedTeams[run.id] = index }
                if !run.status.isTerminal {
                    summary.followUpAttemptID = pin.followUpTarget
                    summary.followUpModes = pin.followUpModes(in: self)
                }
                if let additions = pin.followUps {
                    chat.chatFollowUps.append(contentsOf: additions.map(\.display))
                }
            }
            return summary
        }
        let displays = handoffDisplays(for: deviceID)
        for i in chat.chats.indices {
            let chatID = chat.chats[i].id
            for j in chat.chats[i].messages.indices {
                let message = chat.chats[i].messages[j]
                let handoff = displays[message.id]
                guard message.role == .assistant || message.presentation != nil || message.privateReplyExpiry != nil ||
                    message.handoff != nil || handoff != nil else { continue }
                let output = projectedMessage(message, chatID: chatID, deviceID: deviceID, handoff: handoff)
                if let index = reviewedTeams[message.id] {
                    let hint = projectedNoSubtasks(chat.tasks[index], in: chat.chats[i], original: message, answer: output)
                    chat.tasks[index].noSubtasksDispatched = hint
                }
                if output != message { chat.chats[i].messages[j] = output }
            }
        }
        return chat
    }

    static let interruptedReplyReason = "The server stopped during this reply. Try again to continue."

    /// The name ticket is process-local. For a scoped comparison the
    /// first dispatch (including a local review) spends the one-turn grant,
    /// even if its response was never saved. A claim alone does not.
    func retryRequiresNewMessage(_ task: UUID) -> Bool {
        guard let pin = context.requests[task] else { return false }
        // Scoped Home grants have no ordinary subagentVersion. Even a
        // queued comparison needs a fresh review if the old client could
        // not confirm duplicate copies.
        if let grant = pin.homeResearch, let delivery = grant.delivery,
           !HomeLegacyComparison.permits(grant.subagents, delivery: delivery) { return true }
        if pin.basis?.subagentVersion != nil, !pin.hasReviewedTeamInput, !SharedSubagentGrant.allowReplay { return true }
        if pin.hostActionAttempt != nil && !canContinueReviewedHostActions(task) { return true }
        return pin.selection?.chatBrowse != nil || pin.selection?.agentTools != nil || pin.usesPreferredName || (pin.requiresFreshTeamReview && context.calls.values.contains {
            $0.taskID == task && $0.dispatchedAt != nil
        })
    }

    mutating func recoverChatQueue(startedPairs: Set<UUID> = []) {
        pruneAppleReviews(restarting:true)
        pruneMail(restarting:true)
        for task in interruptedFileHandoffs {
            guard let index = runs.firstIndex(where: { $0.id == task }) else { continue }
            transitionRun(at: index, to: .cancelled)
            runs[index].error = "Private review expired. Start a new request."
            runs[index].updatedAt = .now
        }
        // A shell process cannot be reconstructed from an opaque receipt.
        // Preserve the uncertainty across repeated restarts until cancellation.
        for index in runs.indices where runs[index].status == .running &&
            (runs[index].hostReview?.status == .dispatching || runs[index].hostReview?.status == .unknown) {
            transitionRun(at: index, to: .waiting)
            runs[index].error = "hostActionUnknown"
            runs[index].updatedAt = .now
        }
        for index in runs.indices where !runs[index].status.isTerminal && runs[index].hostReview?.status != .unknown &&
            (startedPairs.contains(runs[index].id) || retryRequiresNewMessage(runs[index].id)) {
            transitionRun(at: index, to: .failed)
            runs[index].error = RunSummary.reselectForNewMessage
            runs[index].updatedAt = .now
        }
        for index in runs.indices where runs[index].status == .running {
            // A research dispatch may already have reached the provider. Never
            // replay the authorization, even if the reply was not committed.
            if context.requests[runs[index].id]?.homeResearch != nil {
                transitionRun(at: index, to: .failed)
                runs[index].error = "The host restarted before a research report was saved."
                runs[index].updatedAt = .now
                continue
            }
            // A save is never a model retry. Leave recovery to the original
            // journal and do not infer whether a dispatched write took effect.
            if runs[index].weeklySave != nil {
                transitionRun(at: index, to: .failed)
                runs[index].error = "reportSave"
                runs[index].updatedAt = .now
                continue
            }
            transitionRun(at: index, to: .waiting)
            let unknown = agentReceipts(runs[index].id).filter { ["unknown","dispatching"].contains($0.1["status"]?.text) }
            for (id,row) in unknown {
                var fields = row.objectValue ?? [:]
                fields["status"] = .string("unknown")
                components.receipts[id] = .object(fields)
            }
            let interrupted = handoff(forTargetTask: runs[index].id)
            let uncertain = !unknown.isEmpty || interrupted.map(unresolvedHandoff) == true
            if uncertain, let record = interrupted, record.status.mayExecute {
                handoffs?.records[record.id]?.status = .unknown
                handoffs?.records[record.id]?.updatedAt = .now
            }
            runs[index].error = uncertain ? "componentUnknown" : Self.interruptedReplyReason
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
    }

    mutating func retireMLXResidency() {
        for index in app.models.indices where app.models[index].kind == .mlx && app.models[index].keepLoaded == true {
            app.models[index].keepLoaded = false
        }
    }

    mutating func discardChatAttachments(for taskID: UUID) {
        pendingChatAttachments?.removeValue(forKey: taskID)
        if pendingChatAttachments?.isEmpty == true { pendingChatAttachments = nil }
    }

    mutating func revokeReplies(from deviceID: UUID) {
        let affected = Set((pendingChatAttachments ?? [:]).compactMap { taskID, attachments in
            attachments.deviceID == deviceID ? taskID : nil
        }).union(context.requests.values.filter { $0.deviceID == deviceID }.map(\.taskID))
            .union(runs.compactMap { run in
                guard !run.status.isTerminal, let record = run.hostReview,
                      record.executor == deviceID || record.reviewer == deviceID ||
                      run.hostActionHistory?.contains(where: { $0.reviewer == deviceID }) == true
                else { return nil }
                return run.id
            })
        for taskID in affected { discardChatAttachments(for: taskID) }
        for index in runs.indices where !runs[index].status.isTerminal &&
            (affected.contains(runs[index].id) || runs[index].weeklySave?.intent.device == deviceID) {
            transitionRun(at: index, to: .cancelled)
            runs[index].updatedAt = .now
            runs[index].approvedCloud = false
            runs[index].error = "The device that requested this reply was revoked."
            context.replyRevision = app.revision + 1
        }
    }

    /// Runs are append-only. Capture changes to existing slots for this commit
    /// only. New slots are derived from the two counts in TaskLedger.
    mutating func transitionRun(at index: Int, to status: WorkStatus) {
        guard runs[index].status != status else { return }
        if status != .running {
            if runs[index].hostReview?.status == .pending { runs[index].hostReview?.status = .expired }
            if runs[index].hostReview?.status == .dispatching { runs[index].hostReview?.status = .unknown }
        }
        if status == .cancelled, runs[index].handoffID != nil { cancelHandoff(runs[index]) }
        runs[index].status = status
        context.taskStorage.observe(runs[index], request: context.requests[runs[index].id])
        if status == .waiting { context.homeWaiting?.insert(index) }
        else { context.homeWaiting?.remove(index) }
        reflectFollowUpTransition(runs[index])
        if status.isTerminal {
            let task = runs[index].id
            if let choice = context.requests[task]?.selection?.preferredName {
                context.nameChoices[choice.ticket] = nil
            }
            context.pendingChatCards[task] = nil
            finishAgentReceipts(task)
            if status != .completed { context.mail[task] = nil }
            context.mail[task]?.pending.removeAll()
            context.mail[task]?.evidence.removeAll()
            context.mail[task]?.drive = .init()
            if context.mail[task]?.driveUse != nil { context.mail[task]?.driveUse = DriveTurn() }
        }
        let revision = app.revision + 1
        if context.transitions?.revision != revision { context.transitions = (revision, []) }
        context.transitions?.indices.insert(index)
    }

    mutating func revise() {
        pruneChatCards()
        if !components.rules.isEmpty { pruneAutomationData() }
        if !context.mail.isEmpty { pruneMail() }
        if !context.modelApprovals.isEmpty { pruneModelReviews() }
        if !context.appleReviews.isEmpty { pruneAppleReviews() }
        pruneServicePreviews()
        app.revision += 1
    }
}
