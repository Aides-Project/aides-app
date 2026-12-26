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
    let fileViews = FileViews()
    let fileCopyQueue = FileCopyQueue()
    let chatGPT: ChatGPTConnection
    let localModels: LocalModelLibrary
    let cloudCatalog: @Sendable (CloudConnectionMethod, String) async throws -> [CloudModel]

    init(
        host: Host,
        chatGPTProvider: ChatGPTConnection.Provider = .init(),
        center: CenterStore = CenterStore(),
        cloudCatalog: @escaping @Sendable (CloudConnectionMethod, String) async throws -> [CloudModel] = {
            try await ModelClient().discoverModels(for: $0, apiKey: $1)
        }
    ) async throws {
        self.host = host
        self.center = center
        self.cloudCatalog = cloudCatalog
        let store = try StateStore(directory: host.directory, defaultState: ServerState())
        self.store = store
        let localModels = LocalModelLibrary(directory: host.modelCacheDirectory, store: store)
        self.localModels = localModels
        let chatGPT = ChatGPTConnection(host: host, store: store, provider: chatGPTProvider)
        self.chatGPT = chatGPT
        jobs = JobRunner(host: host, store: store, chatGPT: chatGPT, localModels: localModels)
        if await store.snapshot().workspaceID == nil {
            try await store.update { state in
                state.workspaceID = UUID()
                state.contextRevision = 0
            }
        }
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
        try await ComponentRegistry(workspace: host.directory).bootstrap(store)
        try await HostAccountVault(host:host).reconcile(store)
        try await OAuthCoordinator.current.backfillIdentities(store:store,host:host)
        try await localModels.restoreProfiles()
        let snapshot = await store.snapshot()
        if let selection = snapshot.operationReviewer {
            await localModels.reviewer.apply(selection, at: snapshot.app.revision, library: localModels)
        }
        if snapshot.components.rules.values.contains(where: { $0["status"]?.text == "running" }) {
            try await store.update { try $0.recoverAutomations() }
        }
        if snapshot.runs.contains(where: { $0.status == .running }) || !snapshot.interruptedMailApprovals.isEmpty ||
            !snapshot.interruptedGmailReviews.isEmpty {
            try await store.update { state in
                state.recoverChatQueue()
                state.context.replyRevision = state.app.revision + 1
                state.revise()
            }
        }
        _ = try? await store.collectArtifactFiles(directory: host.directory)
    }

    func start() async {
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
        let state = await store.snapshot()
        guard let token = request.headers.bearerAuthorization?.token, token.utf8.count == 64,
              let id = state.tokenOwners[Host.digest(token)],
              state.app.devices.contains(where: { $0.id == id }) else {
            throw Abort(.unauthorized, reason: "Pair this device to continue.")
        }
        return id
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
        let (app, running, retired) = try await store.update { state in
            try state.requirePairedDevice(deviceID)
            guard state.app.devices.contains(where: { $0.id == id }) else { throw Abort(.notFound) }
            // A revoked approver or executor can also invalidate a different
            // device's in-flight reply. Runs are append-only.
            let active = state.runs.indices.filter { state.runs[$0].status == .running }
            let accounts = state.components.connections.filter { $0.value["owner"]?.uuid == id }
            for key in accounts.keys { state.retireAccount(key) }
            if !accounts.isEmpty { state.contextRevision = (state.contextRevision ?? 0) + 1 }
            state.retireSyncs(device: id)
            state.app.devices.removeAll { $0.id == id }
            state.devices?.revoke(id)
            state.revokePendingDecisions(by: id)
            state.revokeResourceChoices(for: id)
            state.tokenOwners = state.tokenOwners.filter { $0.value != id }
            state.revokeReplies(from: id)
            let running = active.compactMap { state.runs[$0].status == .cancelled ? state.runs[$0].id : nil }
            state.revise()
            return (id == deviceID ? AppState() : state.chatState(for: deviceID), running, accounts)
        }
        // Only invalidate pending work after the membership change has committed.
        // Late callbacks also re-check the pairing in their own transaction.
        await OAuthCoordinator.current.invalidate(store: store, device: id)
        await chatGPT.cancelSignIns(deviceID: id)
        await ServiceApprovals.shared.invalidate(store, device: id)
        await AppleBroker.shared.invalidate(store: store, device: id)
        await localModels.cancelDownloads(deviceID: id)
        for taskID in running { await jobs.cancel(taskID) }
        try host.deleteComponentSecrets(retired)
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
            state.app.chats.append(Chat(
                title: title, role: .task, projectID: input.projectID, areaID: areaID, id: id,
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

    func message(in id: UUID, input: NewMessage, deviceID: UUID) async throws -> AppState {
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
        let labels = attachments.map(\.label)
        let original = Message(text, role: .user, attachments: labels.isEmpty ? nil : labels)
        let replyID = UUID()
        let snapshots = try await stageSnapshots(input, for: id, message: original.id, reply: replyID, device: deviceID)
        defer { withExtendedLifetime(snapshots) {} }
        return try await change(deviceID: deviceID) { state in
            guard let index = state.app.chats.firstIndex(where: { $0.id == id && $0.archivedAt == nil }) else {
                throw Abort(.notFound)
            }
            guard state.app.devices.contains(where: { $0.id == deviceID }) else { throw Abort(.unauthorized) }
            let selectedID = input.modelID ?? state.app.chats[index].modelID ?? state.app.settings.defaultModelID
            if state.app.models.contains(where: { $0.id == selectedID && $0.needsMLXReplacement }) {
                throw Abort(.conflict, reason: LocalModelMigration.required)
            }
            guard let model = state.app.models.first(where: { $0.id == selectedID && state.app.canUse($0, interactively: true) }),
                  input.modelID != nil || model.kind.isLocal else {
                throw Abort(.badRequest, reason: "Choose a chat model before sending.")
            }
            if let route = input.expectedRoute {
                guard route.modelID == model.id, route.available(in: state.app) else {
                    throw Abort(.conflict, reason: "The model or its connection changed. Choose a model again.")
                }
            }
            if !model.kind.isLocal {
                _ = try Self.required(text, max: 20_000)
                guard input.approveCloud == true else {
                    throw Abort(.forbidden, reason: "Authorize sending this message to the selected cloud provider.")
                }
                if let revision = input.cloudPreferenceRevision, revision != state.app.settings.preferenceRevision {
                    throw Abort(.conflict, reason: "The reply preference changed. Refresh it before sending.")
                }
            }
            if let consent = input.sensitiveReply {
                guard let route = input.expectedRoute, input.approveCloud == true, input.selection == nil,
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
                    guard existing.text == text, existing.attachments == labels,
                          state.matchesSnapshotRetry(attachments, message: existing, in: state.app.chats[index]) else {
                        throw Abort(.conflict, reason: "Select the attachments again before sending another message.")
                    }
                    return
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
            if input.modelID != nil { state.app.chats[index].modelID = model.id }
            var reply = Run(chatID: id, input: message, modelID: model.id,
                            authority: .frozen(cutoff: state.app.revision), approvedCloud: !model.kind.isLocal,
                            id: replyID, operationSeal: try projectWork.map { try TaskBasis.fingerprint($0) })
            reply.cloudCredentialRevision = state.app.cloudConnection(for: model)?.credentialRevision
            reply.cloudPreferenceRevision = model.kind.isLocal ? nil : input.cloudPreferenceRevision
            state.runs.append(reply)
            if let selection = input.selection {
                try state.validateSelection(selection, chat: state.app.chats[index], model: model)
            }
            var request = ContextRequest(
                scope: scope, deviceID: deviceID, taskID: reply.id, origin: message.id, modelID: model.id,
                connectionID: state.app.cloudConnection(for: model)?.id,
                credentialRevision: reply.cloudCredentialRevision, preferenceRevision: state.app.settings.preferenceRevision,
                cutoff: state.app.revision, selection: input.selection, reviewModelID: state.app.settings.reviewModelID,
                contextLength: model.contextLength
            )
            if !attachments.isEmpty {
                state.pendingChatAttachments = (state.pendingChatAttachments ?? [:])
                state.pendingChatAttachments?[reply.id] = PendingChatAttachments(deviceID: deviceID, files: attachments)
            }
            request.projectWork = projectWork
            request.sensitiveReply = input.sensitiveReply
            let turn = try Policy().resolveTurn(request, text:text, selected:input.targetDevice, cloud:!model.kind.isLocal,
                                                sender:input.senderDescription, hostInfo:host.deviceDescription, in:state)
            if projectWork != nil && turn.clarify {
                throw Abort(.conflict,reason:"The project is bound to the workspace host. Review the target.")
            }
            request.deviceTurn = turn
            if let zone = input.componentTimeZone, zone.utf8.count <= 80, TimeZone(identifier:zone) != nil {
                request.componentTimeZone = zone
            }
            if let locale = input.componentLocale, locale.utf8.count <= 80,
               locale.wholeMatch(of:/[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8})*/) != nil {
                request.componentLocale = locale
            }
            var board = state.devices ?? DeviceBoard()
            board.turns.removeAll { $0.chat == id }
            board.turns.append(turn)
            state.devices = board
            try request.freeze(work: reply, model: model, in: state)
            if input.selection?.canvasRevision != nil {
                guard ChatProjection.enabled, input.expectedRoute != nil, input.modelID == model.id,
                      input.targetDevice == nil, (try? state.canvasRevisionSource(request)) != nil else {
                    throw Abort(.conflict, reason: "Review this canvas and model before sending.")
                }
            }
            _ = try RecordEvidence.shared.read(request,state:state,local:model.kind.isLocal,claim:true)
            state.context.requests[reply.id] = request
            state.context.replyRevision = state.app.revision + 1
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
