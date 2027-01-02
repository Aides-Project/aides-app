import AidesCore
import AidesExecution
import Darwin
import Foundation
import Vapor

struct AidesService: Sendable {
    let host: Host
    let store: StateStore<ServerState>
    let jobs: JobRunner
    let widgetReads = WidgetReads()
    let center: CenterStore
    let componentUpdates = ComponentUpdateCoordinator()
    let botPump = BotPump()
    let fileViews = FileViews()
    let fileCopyQueue = FileCopyQueue()
    let chatGPT: ChatGPTConnection
    let localModels: LocalModelLibrary
    let homeCoordinator = HomeCoordinator()
    let researchReviews = HomeResearchReviews()
    let homeInference: HomeInference
    let cloudCatalog: @Sendable (CloudConnectionMethod, String) async throws -> [CloudModel]

    init(
        host: Host,
        chatGPTProvider: ChatGPTConnection.Provider = .init(),
        center: CenterStore = CenterStore(),
        jobClient: ModelClient = ModelClient(),
        cloudCatalog: @escaping @Sendable (CloudConnectionMethod, String) async throws -> [CloudModel] = {
            try await ModelClient().discoverModels(for: $0, apiKey: $1)
        }
    ) async throws {
        self.host = host
        self.center = center
        self.cloudCatalog = cloudCatalog
        let store = try StateStore(directory: host.directory, defaultState: ServerState.newWorkspace())
        self.store = store
        let localModels = LocalModelLibrary(directory: host.modelCacheDirectory, store: store)
        self.localModels = localModels
        homeInference = HomeInference(library: localModels)
        let chatGPT = ChatGPTConnection(host: host, store: store, provider: chatGPTProvider)
        self.chatGPT = chatGPT
        jobs = JobRunner(host: host, store: store, chatGPT: chatGPT, localModels: localModels, client: jobClient)
        if await store.snapshot().workspaceID == nil {
            try await store.update { state in
                state.workspaceID = UUID()
                state.contextRevision = 0
            }
        }
        // Even an unrelated preferences migration can prune automation
        // state. Preserve the original restrictions before the first revise().
        try await store.update { $0.attachServerCustody(host) }
        try await ComponentRegistry(workspace: host.directory).bootstrap(store)
        if await store.snapshot().app.cloudConnections == nil {
            let chatGPTID = await chatGPT.migrationID()
            try await store.update { state in
                state.app.migrateCloudConnections(chatGPTID: chatGPTID)
                state.revise()
            }
        }
        if LocalModelMigration.needsMigration(await store.snapshot()) {
            try await store.update { state in
                LocalModelMigration.apply(to: &state)
                state.revise()
            }
        }
        if await store.snapshot().app.chats.contains(where: { $0.role == .secretary }) {
            try await store.update { state in
                state.retireSecretary()
                state.revise()
            }
        }
        if await store.snapshot().app.models.contains(where: { $0.kind == .mlx && $0.keepLoaded == true }) {
            try await store.update { state in
                state.retireMLXResidency()
                state.revise()
            }
        }
        try await HostAccountVault(host:host).reconcile(store)
        try await OAuthCoordinator.current.backfillIdentities(store:store,host:host)
        try await localModels.restoreProfiles()
        let snapshot = await store.snapshot()
        if let selection = snapshot.operationReviewer {
            await localModels.reviewer.apply(selection, at: snapshot.app.revision, library: localModels)
        }
        if snapshot.components.rules.values.contains(where: { $0["status"]?.text == "running" || $0["purposeGrant"] != nil }) {
            try await store.update { state in
                if state.pruneAutomationData() { state.revise() }
                try state.recoverAutomations()
            }
        }
        let recovered = await store.snapshot()
        // A journal can already identify a child attempt even when a
        // provider handoff was never recorded. Do not open a second team.
        let pendingPair = recovered.runs.contains {
            !$0.status.isTerminal && recovered.context.requests[$0.id]?.requiresFreshTeamReview == true
        }
        let startedPairs: Set<UUID> = pendingPair ? try await store.inspect { state, tx in
            let ledger = TaskLedger(tx)
            return try Set(state.runs.compactMap { run -> UUID? in
                guard !run.status.isTerminal, state.context.requests[run.id]?.requiresFreshTeamReview == true,
                      try ledger.summary(run.id)?.subagentAttempt != nil else { return nil }
                return run.id
            })
        } : []
        if !startedPairs.isEmpty || recovered.runs.contains(where: {
            $0.status == .running || (!$0.status.isTerminal && $0.hostReview?.status != .unknown &&
                recovered.retryRequiresNewMessage($0.id))
        }) || !recovered.interruptedMailApprovals.isEmpty ||
            !recovered.interruptedGmailReviews.isEmpty || !recovered.interruptedFileHandoffs.isEmpty {
            try await store.update { state in
                state.recoverChatQueue(startedPairs: startedPairs)
                state.context.replyRevision = state.app.revision + 1
                state.revise()
            }
        }
        // Rebuild only after recovery, migration and model availability are final.
        try await store.update { state in
            state.context.homeWaiting = Set(state.runs.indices.filter { state.runs[$0].status == .waiting })
            state.context.homePageReviews = Set(state.components.receipts.compactMap {
                $0.value["page"] != nil && $0.value["status"] == .string("waiting") ? $0.key : nil
            })
            state.reconcileHome(now: .now, force: true)
        }
        _ = try? await store.collectArtifactFiles(directory: host.directory)
    }

    func start() async {
        // A structured child receives cancellation even while JobRunner is
        // occupied, and joins its sockets before this service stops.
        async let _ = monitorBotChannels()
        async let _ = homeCoordinator.start(self)
        let editMaintenance = Task { await monitorProjectEditRemovals() }
        defer { editMaintenance.cancel() }
        let artifactMaintenance = Task { await monitorArtifactRemovals() }
        defer { artifactMaintenance.cancel() }
        let updater = Task { await monitorComponentUpdates() }
        await jobs.start { gateway in try await automationTick(gateway: gateway) }
        updater.cancel()
        await componentUpdates.stop()
        await updater.value
    }

    func authenticatedDevice(_ request: Request) async throws -> UUID {
        try await authenticatedSession(request).device
    }

    func createInvite(deviceID: UUID) async throws -> InviteResult {
        // Serialize with revocation. The one-time code also carries the same
        // workspace and issuer checks through redemption, even after restart.
        try await store.inspect { state, _ in
            try state.requirePairedDevice(deviceID)
            guard let workspace = state.workspaceID else { throw Abort(.conflict) }
            return try InviteResult(code: host.createInvite(issuer: .init(workspace: workspace, device: deviceID)))
        }
    }

    func pair(code: String, name: String) async throws -> PairingResult {
        let name = try Self.required(name, max: 80)
        let invalid = Abort(.forbidden, reason: "Invalid or expired pairing code.")
        guard let invite = host.consumeInvite(code) else { throw invalid }
        let token = Host.token()
        let device = PairedDevice(name: name)
        try await store.update { state in
            guard invite.expiresAt >= .now else { throw invalid }
            if let issuer = invite.issuer {
                guard issuer.workspace == state.workspaceID, state.app.devices.contains(where: { $0.id == issuer.device })
                else { throw invalid }
            }
            state.tokenOwners[Host.digest(token)] = device.id
            state.app.devices.append(device)
            state.revise()
        }
        return PairingResult(token: token, deviceID: device.id)
    }

    func revoke(_ id: UUID, deviceID: UUID) async throws -> AppState {
        let (app, running) = try await store.update { state in
            try state.requirePairedDevice(deviceID)
            guard state.app.devices.contains(where: { $0.id == id }) else { throw Abort(.notFound) }
            // A revoked approver or executor can also invalidate a different
            // device's in-flight reply. Runs are append-only.
            let active = state.runs.indices.filter { state.runs[$0].status == .running }
            // Pairing revocation does not authorize account retirement.
            state.detachCustody(from:id)
            state.retireSyncs(device: id)
            state.app.devices.removeAll { $0.id == id }
            state.devices?.revoke(id)
            state.revokePendingDecisions(by: id)
            state.revokeResourceChoices(for: id)
            state.tokenOwners = state.tokenOwners.filter { $0.value != id }
            state.revokeReplies(from: id)
            let running = active.compactMap { state.runs[$0].status == .cancelled ? state.runs[$0].id : nil }
            state.revise()
            return (id == deviceID ? AppState() : state.chatState(for: deviceID), running)
        }
        // Only invalidate pending work after the membership change has committed.
        // Late callbacks also re-check the pairing in their own transaction.
        await OAuthCoordinator.current.invalidate(store: store, device: id)
        await chatGPT.cancelSignIns(deviceID: id)
        await ServiceApprovals.shared.invalidate(store, device: id)
        await AppleBroker.shared.invalidate(store: store, device: id)
        await localModels.cancelDownloads(deviceID: id)
        for taskID in running { await jobs.cancel(taskID) }
        if deviceID != id { try await store.snapshot().requirePairedDevice(deviceID) }
        return app
    }

    func state(after revision: Int? = nil, deviceID: UUID) async throws -> AppState {
        var snapshot = await store.snapshot()
        for _ in 0..<100 {
            guard revision == snapshot.app.revision else { break }
            try Task.checkCancellation()
            await jobs.notifications.waitForTransition()
            snapshot = await store.snapshot()
        }
        guard snapshot.app.devices.contains(where: { $0.id == deviceID }) else { throw Abort(.unauthorized) }
        var app = snapshot.chatState(for: deviceID)
        let metrics = liveMetrics()
        app.metrics.storageBytes = metrics.storage
        app.metrics.processMemoryBytes = metrics.memory
        return app
    }

    func liveMetrics() -> (storage: Int, memory: Int) {
        let storageFiles = ["aides.sqlite3", "aides.sqlite3-wal", "aides.sqlite3-shm"]
        let storage = storageFiles.reduce(0) { total, name in
            let file = host.directory.appending(path: name)
            return total + ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return (storage, result == KERN_SUCCESS ? Int(clamping: info.resident_size) : 0)
    }

    func createChat(_ input: NewChat, deviceID: UUID) async throws -> AppState {
        let title = try Self.required(input.title, max: 120)
        guard input.role == .task || (input.role == .project && input.projectID != nil) else {
            throw Abort(.badRequest, reason: "Create a regular chat instead.")
        }
        return try await change(deviceID: deviceID) { state in
            try state.requirePairedDevice(deviceID)
            let areaID = try state.chatArea(input.areaID, projectID: input.projectID)
            let id = input.id ?? UUID()
            guard !state.app.chats.contains(where: { $0.id == id }) else {
                throw Abort(.conflict, reason: "This chat already exists.")
            }
            let initial = input.automaticallyTitle == true ? ChatTitleGeneration.placeholder(title) : title
            state.app.chats.append(Chat(
                title: initial, role: .task, projectID: input.projectID, areaID: areaID, id: id,
                awaitsAutomaticTitle: input.automaticallyTitle == true ? true : nil
            ))
        }
    }

    func archive(id: UUID, report: String?, deviceID: UUID) async throws -> AppState {
        let report = try report.map { try Self.required($0, max: 3_000) }
        return try await change(deviceID: deviceID) { state in
            try state.requirePairedDevice(deviceID)
            guard let index = state.app.chats.firstIndex(where: { $0.id == id }) else {
                throw Abort(.notFound)
            }
            guard !state.app.chats[index].isAide else { throw Abort(.conflict) }
            guard state.app.chats[index].archivedAt == nil else { return }
            guard !state.runs.contains(where: { $0.chatID == id && !$0.status.isTerminal }) else {
                throw Abort(.conflict, reason: "Finish or cancel the chat’s reply before archiving.")
            }
            state.app.chats[index].archivedAt = .now
            state.app.chats[index].report = report
        }
    }

    func selectChatModel(_ modelID: UUID, in chatID: UUID, deviceID: UUID,
                         expecting route: ChatModelRoute? = nil, previous: UUID? = nil) async throws -> AppState {
        try await change(deviceID: deviceID) { state in
            guard state.app.devices.contains(where: { $0.id == deviceID }) else { throw Abort(.unauthorized) }
            guard let index = state.app.chats.firstIndex(where: { $0.id == chatID && $0.archivedAt == nil }) else {
                throw Abort(.notFound)
            }
            guard state.app.models.contains(where: { $0.id == modelID && state.app.canUse($0, interactively: true) }) else {
                throw Abort(.badRequest, reason: "Choose an available chat model.")
            }
            if let route {
                guard state.app.chats[index].modelID == previous, route.modelID == modelID, route.available(in: state.app) else {
                    throw Abort(.conflict, reason: "The model or its connection changed. Choose a model again.")
                }
            }
            state.app.chats[index].modelID = modelID
        }
    }

    func message(in id: UUID, input supplied: NewMessage, deviceID: UUID, preferredNameRoute: Bool = false,
                 agentToolRoute: Bool = false, terminalVersion: Int? = nil, browseRoute: Bool = false,
                 areaChangeRoute: Bool = false) async throws -> AppState {
        guard supplied.inputPolicyVersion == AppState.currentInputPolicy ||
                (supplied.inputPolicyVersion == nil && supplied.selection?.messageOnly == true &&
                 supplied.selection?.executionTokenLimit == nil &&
                 supplied.selection?.compatibleWithMessageOnly == true) else {
            throw Abort(.conflict, reason: "Update the sending app and review this message and its sources again.")
        }
        guard areaChangeRoute == (supplied.selection?.areaChange != nil),
              areaChangeRoute || supplied.selection?.handoffChatID == nil else { throw Abort(.badRequest) }
        if areaChangeRoute {
            guard ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1",
                  !preferredNameRoute, !agentToolRoute, !browseRoute,
                  supplied.expectedRoute?.modelID == supplied.modelID, supplied.modelID != nil,
                  supplied.requestID != nil, supplied.sensitiveReply == nil, supplied.expectedApproval == nil,
                  supplied.operation == nil, supplied.targetDevice == nil, supplied.attachments?.isEmpty != false,
                  supplied.cloudPreferenceRevision == nil else { throw Abort(.badRequest) }
        }
        guard terminalVersion == supplied.selection?.agentTools?.terminalVersion,
              supplied.selection?.agentTools?.validToolVersion != false,
              agentToolRoute == (supplied.selection?.agentTools != nil),
              browseRoute == (supplied.selection?.chatBrowse != nil),
              !browseRoute || !agentToolRoute,
              (agentToolRoute || browseRoute) == (supplied.agentToolProof != nil) else { throw Abort(.forbidden) }
        if browseRoute { try checkBrowseSubmission(supplied, device: deviceID) }
        if agentToolRoute { try checkToolSubmission(supplied, device: deviceID) }
        // Never put even a spent proof in a submission hash or stored message.
        let input: NewMessage = {
            var clean = supplied
            clean.agentToolProof = nil
            return clean
        }()
        guard preferredNameRoute == (input.selection?.preferredName != nil) else { throw Abort(.badRequest) }
        if preferredNameRoute {
            guard input.selection?.compatibleWithPreferredName == true, input.requestID != nil,
                  input.approveCloud == false, input.cloudPreferenceRevision == nil,
                  input.expectedRoute?.kind.supportsPreferredName == true, input.expectedRoute?.modelID == input.modelID,
                  input.attachments?.isEmpty != false, input.targetDevice == nil,
                  input.operation == nil, input.sensitiveReply == nil else { throw Abort(.forbidden) }
        }
        if let selection = input.selection, selection.messageOnly == true {
            // Reject competing authority before staging files or inspecting
            // an operation. The server still verifies the route and consent.
            guard selection.compatibleWithMessageOnly, input.attachments?.isEmpty != false,
                  input.operation == nil, input.targetDevice == nil, input.sensitiveReply == nil,
                  input.cloudPreferenceRevision == nil, let route = input.expectedRoute, route.modelID == input.modelID
            else { throw Abort(.badRequest, reason: "Only this message cannot be combined with other sources or actions.") }
        }
        guard input.toolkitResourceID == nil, input.toolkitMailAccountID == nil, input.computerObservation == nil else {
            throw Abort(.badRequest, reason: "Toolkit resources and window snapshots are no longer supported.")
        }
        let text = try Self.required(input.text, max: 200_000)
        let attachments = input.attachments ?? []
        do { try ChatFileAttachment.validate(attachments) } catch {
            throw Abort(.badRequest, reason: error.localizedDescription)
        }
        do {
            try CloudBoundary.validate(text, local: true)
            try CloudBoundary.checkFiles(attachments)
        } catch { throw Abort(.badRequest, reason: error.localizedDescription) }
        let digest = try input.requestID.map { _ in try TaskBasis.fingerprint(input) }
        if input.requestID != nil {
            let latest = await store.snapshot()
            if try latest.acceptedSubmission(input.requestID, digest: digest, chatID: id, deviceID: deviceID) {
                return latest.chatState(for: deviceID)
            }
        }
        // Keep the dedicated route for lost acknowledgements only. Never
        // reinterpret an old ticket as a new ordinary or message-only turn.
        guard !preferredNameRoute else {
            throw Abort(.gone, reason: "Preferred names are no longer available for new replies.")
        }
        // All paired HTTP submissions share the composer's model selection,
        // including dedicated review and tool routes. A route cannot opt out.
        let composerRoute = WorkspaceSession.current != nil
        let labels = attachments.map(\.label)
        let messageID = input.requestID.map { ChatSubmission.messageID(device: deviceID, chat: id, request: $0) } ?? UUID()
        let original = Message(text, role: .user, attachments: labels.isEmpty ? nil : labels, id: messageID)
        let replyID = UUID()
        let snapshots = try await stageSnapshots(input, for: id, message: original.id, reply: replyID,
                                                 device: deviceID, composerRoute: composerRoute)
        defer { withExtendedLifetime(snapshots) {} }
        return try await store.update { state in
            if try state.acceptedSubmission(input.requestID, digest: digest, chatID: id, deviceID: deviceID) {
                return state.chatState(for: deviceID)
            }
            guard let index = state.app.chats.firstIndex(where: { $0.id == id && $0.archivedAt == nil }) else {
                throw Abort(.notFound)
            }
            let model = try input.selectedModel(for: state.app.chats[index], in: state.app, composerRoute: composerRoute)
            if !model.kind.isLocal {
                _ = try Self.required(text, max: 20_000)
                guard input.approveCloud == true || input.sensitiveReply != nil else {
                    throw Abort(.forbidden, reason: "Authorize sending this message to the selected cloud provider.")
                }
                if let revision = input.cloudPreferenceRevision, revision != state.app.settings.preferenceRevision {
                    throw Abort(.conflict, reason: "The reply preference changed. Refresh it before sending.")
                }
            }
            if let consent = input.sensitiveReply {
                guard let route = input.expectedRoute, input.approveCloud == false, input.selection == nil,
                      input.cloudPreferenceRevision == nil, consent.current(),
                      consent.matches(text: text, chatID: id, route: route),
                      CloudBoundary.classify(text) == .sensitive,
                      !state.context.requests.values.contains(where: { $0.sensitiveReply?.id == consent.id }) else {
                    throw Abort(.forbidden, reason: "Review this message and the receiving model again.")
                }
            } else if !model.kind.isLocal {
                do { try CloudBoundary.validate(text) } catch {
                    throw Abort(.badRequest, reason: error.localizedDescription)
                }
            }
            if !attachments.isEmpty {
                let ids = Set(labels.map(\.id))
                if let existing = state.app.chats[index].messages.first(where: { previous in
                    previous.attachments?.contains(where: { ids.contains($0.id) }) == true
                }) {
                    // A keyed retry must have matched acceptedSubmission above.
                    // An attachment identifier alone cannot identify its sender.
                    guard input.requestID == nil,
                          let prior = state.runs.first(where: { $0.chatID == id && $0.inputMessageID == existing.id }),
                          prior.submissionID == nil, prior.modelID == model.id,
                          state.context.requests[prior.id]?.deviceID == deviceID,
                          existing.text == text, existing.attachments == labels,
                          state.matchesSnapshotRetry(attachments, message: existing, in: state.app.chats[index]) else {
                        throw Abort(.conflict, reason: "Select the attachments again before sending another message.")
                    }
                    return state.chatState(for: deviceID)
                }
                guard model.supportsLocalFiles else {
                    throw Abort(.badRequest, reason: "Select an available local model before attaching files or folders.")
                }
                guard !labels.contains(where: { $0.isImage == true }) || model.acceptsLocalImages else {
                    throw Abort(.badRequest, reason: "Choose a local model with image input to send pictures.")
                }
                guard (state.pendingChatAttachments?.count ?? 0) < PendingChatAttachments.maximumPendingMessages else {
                    throw Abort(.conflict, reason: "Finish or cancel some existing messages with attachments and try again.")
                }
            }
            let projectWork = try input.operation.map { intent -> ProjectAuthority in
                guard ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1" else {
                    throw Abort(.forbidden, reason: "Project operations are disabled on the host.")
                }
                return try Policy().freeze(intent, chat: state.app.chats[index], model: model,
                                           in: state, reviewer: state.operationReviewer?.id)
            }
            guard snapshots.items.count == attachments.filter({ $0.keepSnapshot == true }).count else {
                throw Abort(.conflict, reason: "Select the attachments again before sending another message.")
            }
            let scope = try state.resolve(state.app.chats[index])
            let message = try snapshots.attach(to: original, scope: scope, state: &state)
            state.app.chats[index].messages.append(message)
            state.app.chats[index].modelID = model.id
            try state.enqueueMessage(message, input: input, replyID: replyID, deviceID: deviceID,
                                     scope: scope, model: model, hostInfo: host.deviceDescription,
                                     projectWork: projectWork, submissionDigest: digest,
                                     agentToolRoute: agentToolRoute, browseRoute: browseRoute,
                                     areaChangeRoute: areaChangeRoute)
            state.revise()
            return state.chatState(for: deviceID)
        }
    }

    func addModel(_ input: NewModel, deviceID: UUID) async throws -> AppState {
        #if DEBUG
        guard input.kind == .mock else {
            throw Abort(.badRequest, reason: "Add or download models in Settings → Models.")
        }
        let name = try Self.required(input.name, max: 80)
        let model = try Self.required(input.model, max: 200)
        let profile = ModelProfile(name: name, kind: .mock, endpoint: "", model: model)
        return try await change(deviceID: deviceID) { state in
            try state.requirePairedDevice(deviceID)
            state.app.models.append(profile)
            if input.kind.isLocal && state.app.settings.defaultModelID == nil {
                state.app.settings.defaultModelID = profile.id
            }
        }
        #else
        throw Abort(.badRequest, reason: "Add or download models in Settings → Models.")
        #endif
    }

    func updateSettings(_ input: SettingsChange, deviceID: UUID) async throws -> AppState {
        let preference = try input.preference.map { try Self.optional($0, max: 2_000) }
        let current = await store.snapshot()
        try current.requirePairedDevice(deviceID)
        let newDefault = current.app.models.first { $0.id == input.defaultModelID }
        let contextMaximum = if let newDefault, newDefault.kind == .mlx {
            await localModels.variant(for: newDefault.model)?.contextLength
        } else {
            nil as Int?
        }
        let result = try await change(deviceID: deviceID) { state in
            try state.requirePairedDevice(deviceID)
            // Check the editor's baseline inside the transaction, including changes
            // committed before this request reached the host.
            let before = input.expected ?? SettingsBaseline(current.app.settings)
            let latest = state.app.settings
            guard input.defaultModelID == nil || before.defaultModelID == latest.defaultModelID,
                  (input.reviewModelID == nil && input.clearReviewModel != true) || before.reviewModelID == latest.reviewModelID,
                  preference == nil || before.preferenceRevision == latest.preferenceRevision else {
                throw Abort(.conflict, reason: "These settings changed. Refresh before saving.")
            }
            if let id = input.defaultModelID, id != state.app.settings.defaultModelID {
                guard let index = state.app.models.firstIndex(where: { $0.id == id && $0.kind.isLocal && $0.canRun }) else {
                    throw Abort(.badRequest, reason: "The default chat model must be local.")
                }
                if let previous = state.app.models.first(where: {
                    $0.id == state.app.settings.defaultModelID && $0.needsMLXReplacement
                }), let contextMaximum, state.app.models[index].kind == .mlx {
                    if let context = previous.contextLength, context <= contextMaximum, state.app.models[index].contextLength == nil {
                        state.app.models[index].contextLength = context
                    }
                }
                state.app.settings.defaultModelID = id
            }
            if let review = input.reviewModelID {
                guard review == state.app.settings.reviewModelID ||
                      state.app.models.contains(where: { $0.id == review && $0.supportsLocalReview }) else {
                    throw Abort(.badRequest, reason: "Select an available local review model.")
                }
                state.app.settings.reviewModelID = review
            } else if input.clearReviewModel == true {
                state.app.settings.reviewModelID = nil
            }
            if let preference, preference != state.app.settings.preference {
                state.app.settings.preference = preference
                state.app.settings.preferenceRevision += 1
            }
        }
        return result
    }

    func change(deviceID: UUID, _ body: @Sendable (inout ServerState) throws -> Void) async throws -> AppState {
        try await store.update { state in
            try body(&state)
            state.revise()
            return state.chatState(for: deviceID)
        }
    }

    static func optional(_ value: String, max: Int) throws -> String {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= max * 4, value.count <= max else { throw Abort(.badRequest, reason: "Text is too long.") }
        return value
    }

    static func required(_ value: String, max: Int) throws -> String {
        let value = try optional(value, max: max)
        guard !value.isEmpty else { throw Abort(.badRequest, reason: "Enter a value.") }
        return value
    }
}

extension NewMessage {
    /// A new chat may have no saved model yet. A concurrent change to an
    /// existing selection invalidates the composer's confirmation. Check the
    /// same target before preparing retained files and when committing.
    func selectedModel(for chat: Chat, in app: AppState, composerRoute: Bool) throws -> ModelProfile {
        guard let modelID, let model = app.models.first(where: { $0.id == modelID }) else {
            throw Abort(.badRequest, reason: "Choose a chat model before sending.")
        }
        if model.needsMLXReplacement { throw Abort(.conflict, reason: LocalModelMigration.required) }
        if composerRoute && (expectedRoute == nil || (chat.modelID != nil && chat.modelID != modelID)) {
            throw Abort(.conflict, reason: "The model or its connection changed. Choose a model again.")
        }
        if let expectedRoute {
            guard ChatModelRoute(model, in: app) == expectedRoute else {
                throw Abort(.conflict, reason: "The model or its connection changed. Choose a model again.")
            }
        } else if !app.canUse(model, interactively: true) {
            throw Abort(.badRequest, reason: "Choose a chat model before sending.")
        }
        return model
    }
}
