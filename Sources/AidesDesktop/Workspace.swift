import AidesCore
import Foundation
import Observation

@MainActor
@Observable
final class Workspace {
    var state = AppState()
    private(set) var address = ServerEndpoint.localAddress
    let deviceName = Host.current().localizedName ?? "Mac"
    var newInvite: String?
    let isPreview: Bool
    let previewHost: URL?
    @ObservationIgnored private var previewProcess: Process?

    func stopContextPreview() {
        if let previewProcess, previewProcess.isRunning { previewProcess.terminate() }
        previewProcess = nil
    }
    private(set) var draftApprovals: [UUID: ApprovalMode] = [:]
    var projectSelections: [UUID: ProjectSelection] = [:]
    var turnSelections: [UUID: TurnSelection] = [:]
    var chatRoutesSeen: [UUID: ChatModelRoute] = [:]
    var cloudError: String?
    var error: String?
    var connectionError: String?
    private(set) var connectionActionError: String?
    var isWorking = false
    var isConnected = false
    var deviceID: UUID?
    private(set) var isConnectionBusy = true
    private(set) var workspaceResetRevision = 0
    private(set) var localServerStatus = "Starting local App Server…"
    private var connection = WorkspaceConnection(mode: .local)
    private var hasLoadedConnection = false
    private let connectionStore = WorkspaceConnectionStore.application

    var isLocalMode: Bool { connection.mode.isLocal }
    var hasPendingTransition: Bool { connection.transition != nil }

    private var drafts = ReplyDrafts()
    private(set) var taskProgress: [UUID: TaskProgress]?
    private(set) var replyOrigins: [UUID: UUID]?
    // The transcript subscribes to changes in drafts and durable messages.
    // Only individual progress rows observe taskProgress on a pure step.
    private var draftOwners: [UUID: TaskProgress]?
    @ObservationIgnored private var syncCursor: SyncCursor?
    private let subscriptions = WorkspaceSubscriptions()
    @ObservationIgnored private var client: ServerClient?
    @ObservationIgnored private var hasRestored = false
    private(set) var finishedInitialRestore = false
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?

    @ObservationIgnored private var chatGPTStatusTask: Task<Void, Never>?

    init(preview: Bool = false) {
        #if DEBUG
        let fixture = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "data")
        previewHost = preview && CloudPreviewData.isPreview &&
            Bundle.main.object(forInfoDictionaryKey: "AidesContextPreview") as? Bool == true ? fixture : nil
        #else
        previewHost = nil
        #endif
        isPreview = preview && previewHost == nil
        if isPreview {
            state = CloudPreviewData.initialState()
            do {
                try AreaPreviewStore()?.restore(into: &state)
            } catch {
                self.error = error.localizedDescription
            }
            isConnected = true
            isConnectionBusy = false
            localServerStatus = "Local App Server is running."
        }
    }

    func restore() async {
        guard !isPreview, !hasRestored else { return }
        hasRestored = true
        isConnectionBusy = false
        await Task { await retryConnection() }.value
        finishedInitialRestore = true
    }

    func retryConnection() async {
        if let previewHost {
            do {
                let descriptor = try LocalImport.read(previewHost.appending(path: "preview.json"), limit: 2048)
                let fixture = try JSONDecoder().decode(PreviewHost.self, from: descriptor)
                let endpoint = try ServerEndpoint("http://127.0.0.1:\(fixture.port)")
                #if DEBUG
                if previewProcess?.isRunning != true {
                    let process = Process()
                    process.executableURL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/AidesServer")
                    process.arguments = ["serve"]
                    process.environment = [
                        "PATH": "/usr/bin:/bin", "AIDES_DATA_DIR": previewHost.path,
                        "AIDES_PORT": String(fixture.port), "AIDES_HOST": "127.0.0.1",
                        "AIDES_MODEL_CACHE_DIR": previewHost.deletingLastPathComponent().appending(path: "weights").path
                    ]
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    try process.run()
                    previewProcess = process
                }
                try await waitForLocalService(ServerClient(endpoint: endpoint))
                guard previewProcess?.isRunning == true else { throw ServerError.invalidAddress }
                try await connect(endpoint, credential: fixture.credential)
                #endif
            } catch { connectionError = error.localizedDescription }
            return
        }
        await connectionOperation {
            try await loadConnection()
            let rolledBackLocal = connection.transition?.step == .checkingRemote
            if hasPendingTransition {
                try await transition().resume(connection)
            }
            if !rolledBackLocal {
                try await openConfiguredConnection()
            }
        }
    }

    func localWorkspaceRequiresConfirmation() async -> Bool? {
        guard !isPreview, isLocalMode, !hasPendingTransition, !isConnectionBusy, !isWorking else { return nil }
        var required: Bool?
        await connectionOperation(reportWhileConnected: true) {
            try await loadConnection()
            if isLocalMode {
                required = try await localWorkspaceHasData(automaticDevice: deviceID)
            }
        }
        return required
    }

    func switchToLocal() async {
        guard !hasPendingTransition else { return }
        await connectionOperation {
            try await loadConnection()
            guard case .remote(let oldAddress) = connection.mode else { return }
            try await transition().leaveRemote(oldAddress, for: .local)
            try await openConfiguredConnection()
        }
    }

    func switchToRemote(address requestedAddress: String, code: String, name: String, confirmed: Bool) async {
        guard !hasPendingTransition else { return }
        await connectionOperation(reportWhileConnected: true) {
            try await loadConnection()
            let endpoint = try ServerEndpoint(requestedAddress)
            guard !endpoint.isLoopback else { throw ConnectionChangeError.enterRemoteAddress }
            let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { throw ConnectionChangeError.enterPairingCode }
            let target = endpoint.url.absoluteString
            switch connection.mode {
            case .local:
                let localEndpoint = try await configuredLocalEndpoint()
                let automaticDevice = try CredentialStore.read(for: localEndpoint)?.deviceID
                let location = try await LocalService.run("workspace-location")
                try await transition(pairCode: code, name: name, automaticDevice: automaticDevice)
                    .switchToRemote(fromLocalAt: localEndpoint.url.absoluteString, location: location,
                                    to: target, confirmed: confirmed)
                try await connectSavedRemote(endpoint)
            case .remote(let current):
                if current != target {
                    try await transition().leaveRemote(current, for: .remote(target))
                }
                let (credential, initial) = try await verifyPairing(code, name: name, endpoint: endpoint) {
                    try CredentialStore.save($0, for: endpoint)
                }
                activate(endpoint, credential: credential, state: initial)
            }
        }
    }

    private func loadConnection() async throws {
        guard !hasLoadedConnection else { return }
        if let saved = try connectionStore.load() {
            connection = saved
        } else {
            let legacy = UserDefaults.standard.string(forKey: "aides.serverAddress")
            let endpoint = legacy.flatMap { try? ServerEndpoint($0) }
            let mode: WorkspaceServerMode
            if let endpoint, endpoint.url.absoluteString != ServerEndpoint.localAddress {
                let local = endpoint.isLoopback ? try? await configuredLocalEndpoint() : nil
                mode = endpoint.url == local?.url ? .local : .remote(endpoint.url.absoluteString)
            } else {
                mode = .local
            }
            try persistConnection(WorkspaceConnection(mode: mode))
        }
        hasLoadedConnection = true
        if case .remote(let remote) = connection.mode { address = remote }
    }

    private func persistConnection(_ next: WorkspaceConnection) throws {
        try connectionStore.save(next)
        connection = next
        if case .remote(let remote) = next.mode { address = remote }
        UserDefaults.standard.removeObject(forKey: "aides.serverAddress")
    }

    private func connectionOperation(reportWhileConnected: Bool = false, _ action: () async throws -> Void) async {
        guard !isPreview, !isConnectionBusy, !isWorking else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        isConnectionBusy = true
        connectionActionError = nil
        let previousConnectionError = connectionError
        connectionError = nil
        defer { isConnectionBusy = false }
        do {
            try await action()
        } catch is CancellationError {
            connectionError = "Connection setup was interrupted. Try again."
        } catch {
            if reportWhileConnected && isConnected {
                connectionActionError = error.localizedDescription
                connectionError = previousConnectionError
            } else {
                connectionError = error.localizedDescription
            }
            if (error as? ServerError)?.isUnauthorized != true {
                scheduleRemoteReconnect()
            }
        }
    }

    private func transition(
        pairCode: String = "", name: String = "", automaticDevice: UUID? = nil
    ) -> WorkspaceTransition {
        WorkspaceTransition(
            save: { try self.persistConnection($0) },
            hasLocalData: { try await self.localWorkspaceHasData(automaticDevice: automaticDevice) },
            stopLocal: { location in
                self.disconnect()
                try await self.disableLocalServer(location: location)
            },
            startLocal: { try await self.openLocal() },
            verifyRemote: { address, id in
                let endpoint = try ServerEndpoint(address)
                _ = try await self.verifyPairing(pairCode, name: name, endpoint: endpoint) {
                    try CredentialStore.stage($0, transitionID: id)
                }
            },
            finalizeRemoteCredential: { remote, id in
                let endpoint = try ServerEndpoint(remote)
                try CredentialStore.finalize(transitionID: id, for: endpoint)
            },
            eraseLocal: { location in
                _ = try await LocalService.run("erase-workspace", arguments: [location])
            },
            clearClient: { try self.clearClientWorkspace(at: $0) },
            clearSavedRemoteCredential: { try CredentialStore.delete(for: ServerEndpoint($0)) },
            prepareFreshLocal: { id in
                _ = try await LocalService.run("prepare-fresh", arguments: [id.uuidString])
            },
            discardRemoteCredential: { try CredentialStore.discard(transitionID: $0) }
        )
    }

    private func clearClientWorkspace(at oldAddress: String) throws {
        disconnect()
        workspaceResetRevision += 1
        try WorkspaceClientData.clear(for: ServerEndpoint(oldAddress))
    }

    private func localWorkspaceHasData(automaticDevice: UUID?) async throws -> Bool {
        let arguments = automaticDevice.map { [$0.uuidString] } ?? []
        return try await LocalService.run("workspace-data", arguments: arguments) != "no"
    }

    private func configuredLocalEndpoint() async throws -> ServerEndpoint {
        try await ServerEndpoint(LocalService.run("address"))
    }

    private func openConfiguredConnection() async throws {
        switch connection.mode {
        case .local:
            try await openLocal()
        case .remote(let address):
            try await disableLocalServer()
            try await connectSavedRemote(ServerEndpoint(address))
        }
    }

    private func disableLocalServer(location: String? = nil) async throws {
        do {
            _ = try await LocalService.run("stop", arguments: location.map { [$0] } ?? [])
            localServerStatus = "Local App Server is disabled."
        } catch {
            localServerStatus = "Could not disable the local App Server."
            throw error
        }
    }

    private func openLocal() async throws {
        localServerStatus = "Starting local App Server…"
        do {
            let endpoint = try await configuredLocalEndpoint()
            address = endpoint.url.absoluteString
            _ = try await LocalService.run("start")
            try await waitForLocalService(ServerClient(endpoint: endpoint))
            localServerStatus = "Local App Server is running."
            if let credential = try CredentialStore.read(for: endpoint) {
                do {
                    try await connect(endpoint, credential: credential)
                    return
                } catch let failure as ServerError where failure.isUnauthorized {
                    try CredentialStore.delete(for: endpoint)
                }
            }
            let code = try await LocalService.run("invite")
            let (credential, initial) = try await verifyPairing(code, name: deviceName, endpoint: endpoint) {
                try CredentialStore.save($0, for: endpoint)
            }
            activate(endpoint, credential: credential, state: initial)
        } catch {
            if localServerStatus == "Starting local App Server…" {
                localServerStatus = "Could not connect to the local App Server."
            }
            throw error
        }
    }

    private func connectSavedRemote(_ endpoint: ServerEndpoint) async throws {
        guard let credential = try CredentialStore.read(for: endpoint) else {
            throw ConnectionChangeError.enterPairingCode
        }
        try await connect(endpoint, credential: credential)
    }

    private func scheduleRemoteReconnect() {
        guard !isConnected, !hasPendingTransition, case .remote(let address) = connection.mode,
              let endpoint = try? ServerEndpoint(address),
              (try? CredentialStore.read(for: endpoint)) != nil else { return }
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            await self.retryConnection()
        }
    }

    private func waitForLocalService(_ client: ServerClient) async throws {
        // launchd may wait up to its ten-second throttle interval after a restart.
        for _ in 0..<50 {
            try Task.checkCancellation()
            do {
                let _: HealthResponse = try await client.get(["health"])
                return
            } catch {
                try await Task.sleep(for: .milliseconds(300))
            }
        }
        throw ConnectionChangeError.localServiceStillStarting
    }

    private func verifyPairing(
        _ code: String, name: String, endpoint: ServerEndpoint,
        save: (AccountCredential) throws -> Void
    ) async throws -> (AccountCredential, WorkspaceSubscriptions.Baseline) {
        let service = ServerClient(endpoint: endpoint)
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let credential: AccountCredential = try await service.post(
            ["pair"], body: PairRequest(code: code, name: name.isEmpty ? "Mac" : name)
        )
        let authenticated = ServerClient(endpoint: endpoint, credential: credential)
        do {
            let initial = try await WorkspaceSubscriptions.Source.server(authenticated).connect()
            try save(credential)
            return (credential, initial)
        } catch {
            let _: AppState? = try? await authenticated.delete(["devices", credential.deviceID.uuidString])
            throw error
        }
    }

    private func connect(_ endpoint: ServerEndpoint, credential: AccountCredential) async throws {
        let service = ServerClient(endpoint: endpoint, credential: credential)
        let initial = try await WorkspaceSubscriptions.Source.server(service).connect()
        activate(endpoint, credential: credential, state: initial)
    }

    private func activate(_ endpoint: ServerEndpoint, credential: AccountCredential,
                          state initial: WorkspaceSubscriptions.Baseline) {
        let service = ServerClient(endpoint: endpoint, credential: credential)
        replaceSession(service, with: initial)
        deviceID = credential.deviceID
        address = endpoint.url.absoluteString
        isConnected = true
        connectionError = nil
        subscribe(service, after: initial.sync)
    }

    private func subscribe(_ service: ServerClient, after sync: WorkspaceSync?) {
        subscriptions.start(using: .server(service), after: sync,
                            state: { [weak self] in self?.state },
                            revision: { [weak self] in self?.state.revision }) { [weak self] in
            self?.receive($0)
        }
    }

    private func replaceSession(_ service: ServerClient, with initial: WorkspaceSubscriptions.Baseline) {
        client?.requests?.invalidate()
        var next = service
        next.requests = ConnectionRequests { [weak self] in self?.receive(.revoked) }
        client = next
        chatGPTStatusTask?.cancel()
        draftApprovals.removeAll()
        projectSelections.removeAll()
        turnSelections.removeAll()
        chatRoutesSeen.removeAll()
        newInvite = nil
        drafts = ReplyDrafts()
        taskProgress = initial.sync?.progress
        replyOrigins = initial.sync?.origins
        syncCursor = initial.sync?.cursor
        draftOwners = taskProgress?.filter { $0.value.status == .running }
        state = initial.state
    }

    private func disconnect() {
        draftApprovals.removeAll()
        projectSelections.removeAll()
        turnSelections.removeAll()
        chatRoutesSeen.removeAll()
        chatGPTStatusTask?.cancel()
        chatGPTStatusTask = nil
        cloudError = nil
        subscriptions.stop()
        client?.requests?.invalidate()
        client = nil
        drafts = ReplyDrafts()
        taskProgress = nil
        replyOrigins = nil
        syncCursor = nil
        draftOwners = nil
        deviceID = nil
        state = AppState()
        newInvite = nil
        isConnected = false
        connectionError = nil
    }

    private func receive(_ update: WorkspaceSubscriptions.Update) {
        switch update {
        case .baseline(let initial):
            guard let client else { return }
            if let previous = syncCursor, let next = initial.sync?.cursor,
               previous.workspaceID == next.workspaceID, previous.generation == next.generation,
               next.position >= previous.position {
                apply(initial.state)
                syncCursor = next
                taskProgress = initial.sync?.progress
                replyOrigins = initial.sync?.origins
                draftOwners = taskProgress?.filter { $0.value.status == .running }
            } else {
                // Restart the draft cursor as well on rollback or a new log.
                var service = client
                service.requests = nil
                replaceSession(service, with: initial)
                subscribe(service, after: initial.sync)
            }
            connectionError = nil
        case .merged(let merge):
            if let next = merge.state { apply(next) }
            syncCursor = merge.sync.cursor
            if !merge.events.isEmpty { taskProgress = merge.sync.progress }
            if merge.events.contains(where: { $0.phase == .started || $0.status != .running }) {
                replyOrigins = merge.sync.origins
            }
            for item in merge.events where item.phase == .started || item.status != .running {
                draftOwners?[item.taskID] = item.status == .running ? item : nil
            }
            if connectionError != nil { connectionError = nil }
        case .snapshot(let next):
            apply(next)
            connectionError = nil
        case .draft(let preview):
            drafts.receive(preview)
        case .interrupted:
            connectionError = "Connection interrupted. Reconnecting to the server…"
        case .revoked:
            disconnect()
            error = "This device is no longer authorized. Pair it again from your server Mac."
        }
    }

    func replyPreview(for chatID: UUID) -> ReplyPreview? {
        drafts.preview(for: chatID, in: state, progress: draftOwners)
    }

    func replySteps(for task: UUID, origin: UUID, after sequence: Int) async throws -> TaskProgressPage {
        guard let syncCursor, replyOrigins?[task] == origin else { throw CancellationError() }
        let page: TaskProgressPage = try await authenticated().get(["tasks", task.uuidString, "progress"],
            query: [URLQueryItem(name: "after", value: String(sequence))])
        guard self.syncCursor?.generation == syncCursor.generation,
              replyOrigins?[task] == origin else { throw CancellationError() }
        guard let summary = page.summary, summary.taskID == task,
              summary.workspaceID == syncCursor.workspaceID, summary.originMessageID == origin else {
            throw ServerError.invalidResponse
        }
        return page
    }

    private func apply(_ newState: AppState) {
        guard newState.revision >= state.revision else { return }
        drafts.discardStopped(in: newState)
        state = newState
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard !isWorking, !isConnectionBusy else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do { try await operation() }
        catch is CancellationError {}
        catch { self.error = error.localizedDescription }
    }

    func authenticated() throws -> ServerClient {
        guard let client else {
            throw ServerError.response(status: 401, message: "Pair this Mac with an aides server first.")
        }
        return client
    }

    private func update<Body: Encodable & Sendable>(_ route: [String], _ body: Body,
                                                   query: [URLQueryItem] = []) async throws {
        let newState: AppState = try await authenticated().post(route, body: body, query: query)
        apply(newState)
    }

    var canConnectChatGPTOnThisMac: Bool {
        isPreview || (isConnected && client?.endpoint.url.host == "127.0.0.1")
    }

    func startChatGPTSignIn(replacing: Bool) async -> URL? {
        guard !isPreview else { return nil }
        var address: URL?
        let started = await cloudAction {
            let result: ChatGPTSignIn = try await authenticated().post(["models", "chatgpt", "sign-in"], body: CloudSignInForm(replace: replacing))
            address = result.url
        }
        if started { monitorChatGPTSignIn() }
        return address
    }

    private func monitorChatGPTSignIn() {
        chatGPTStatusTask?.cancel()
        let previous = state.cloudConnections?.first { $0.method == .chatGPTSubscription }
        chatGPTStatusTask = Task { [weak self] in
            for _ in 0..<123 {
                do {
                    try await Task.sleep(for: .seconds(5))
                    guard let self else { return }
                    let current = state.cloudConnections?.first { $0.method == .chatGPTSubscription }
                    if current?.id != previous?.id || current?.credentialRevision != previous?.credentialRevision { return }
                    let status: CloudSignInStatus = try await authenticated().get(["models", "chatgpt", "sign-in"])
                    if let message = status.error {
                        cloudError = message
                        return
                    }
                } catch is CancellationError {
                    return
                } catch {
                    // The existing state poll remains responsible for reconnection.
                    continue
                }
            }
        }
    }

    func refreshChatGPTModels() async {
        _ = await cloudAction {
            guard !isPreview else { return }
            try await update(["models", "chatgpt", "refresh"], ChatGPTAction())
        }
    }

    func completePreviewChatGPTSignIn(replacing: Bool) async -> Bool {
        guard isPreview else { return false }
        return await cloudAction {
            try savePreviewCloudConnection(.chatGPTSubscription, replacing: replacing)
        }
    }

    func saveCloudKey(method: CloudConnectionMethod, key: String, replacing: Bool) async -> Bool {
        await cloudAction {
            if isPreview {
                guard key.count >= 4 else {
                    throw StorageError("Use at least four characters for a preview key.")
                }
                try savePreviewCloudConnection(method, replacing: replacing)
            } else {
                try await update(["models", "cloud", method.rawValue, "key"], CloudKeyForm(apiKey: key, replace: replacing))
            }
        }
    }

    private func savePreviewCloudConnection(_ method: CloudConnectionMethod, replacing: Bool) throws {
        let exists = state.cloudConnections?.contains(where: { $0.method == method }) == true
        guard exists == replacing else { throw StorageError("The connection changed. Refresh the list and try again.") }
        CloudPreviewData.save(method, to: &state)
    }

    func enableCloudConnection(_ id: UUID) async -> Bool {
        await cloudAction {
            if isPreview {
                guard state.enableCloudConnection(id) else { throw StorageError("The connection is no longer available.") }
            } else {
                try await update(["models", "cloud", id.uuidString, "enable"], ChatGPTAction())
            }
        }
    }

    func removeCloudConnection(_ id: UUID) async -> Bool {
        await cloudAction {
            if isPreview {
                state.cloudConnections?.removeAll { $0.id == id }
                state.models.removeAll { $0.connectionID == id }
            } else if state.cloudConnections?.contains(where: { $0.id == id && $0.method == .chatGPTSubscription }) == true {
                let result: ChatGPTSignOut = try await authenticated().delete(["models", "chatgpt"])
                apply(result.state)
                if !result.revoked {
                    cloudError = "Signed out on this Mac. OpenAI did not confirm revocation. You can disconnect Aides in ChatGPT Settings."
                }
            } else {
                let result: AppState = try await authenticated().delete(["models", "cloud", id.uuidString])
                apply(result)
            }
        }
    }

    private func cloudAction(_ operation: () async throws -> Void) async -> Bool {
        guard !isWorking, !isConnectionBusy else { return false }
        isWorking = true
        cloudError = nil
        defer { isWorking = false }
        do {
            try await operation()
            return true
        } catch is CancellationError {
            return false
        } catch {
            cloudError = error.localizedDescription
            return false
        }
    }

    private func submitArea(_ route: [String], _ input: AreaDetails) async throws {
        guard state.supportsExtendedAreaAppearance || !input.needsExtendedAppearance else {
            throw ServerError.response(status: 409, message: "Update the host to save this Area icon or color.")
        }
        try await update(route, input)
    }

    static let areaAppearanceWarning = "The host saved the Area with a different appearance. Update the host to use this icon or color."

    private func recordAreaAppearance(_ area: Area, icon: AreaIcon, tint: AreaTint) {
        if area.icon == icon && area.tint == tint {
            AreaIconCatalog.record(icon)
        } else {
            // First-generation hosts ignore symbol/color. The Area was saved,
            // so dismiss the sheet once and report the discrepancy in the workspace.
            error = Self.areaAppearanceWarning
        }
    }

    func createArea(name: String, icon: AreaIcon, tint: AreaTint = .monochrome) async -> UUID? {
        let id = UUID()
        await perform {
            if isPreview {
                try updatePreviewWorkspace { next in
                    next.areas.append(Area(id: id, name: name, icon: icon, sortOrder: next.areas.count, tint: tint))
                }
            } else {
                try await submitArea(["areas"], AreaDetails(id: id, name: name, icon: icon, tint: tint))
            }
        }
        guard let created = state.areas.first(where: { $0.id == id }) else { return nil }
        recordAreaAppearance(created, icon: icon, tint: tint)
        return created.id
    }

    func updateArea(id: UUID, name: String, icon: AreaIcon, tint: AreaTint = .monochrome) async -> Area? {
        var saved: Area?
        await perform {
            if isPreview {
                guard let index = state.areas.firstIndex(where: { $0.id == id }) else { return }
                try updatePreviewWorkspace { next in
                    next.areas[index].name = name
                    next.areas[index].icon = icon
                    next.areas[index].tint = tint
                }
            } else {
                try await submitArea(["areas", id.uuidString], AreaDetails(name: name, icon: icon, tint: tint))
            }
            saved = state.areas.first { $0.id == id }
            if let saved { recordAreaAppearance(saved, icon: icon, tint: tint) }
        }
        return saved
    }

    func moveArea(_ id: UUID, up: Bool) async {
        let move = AreaMove(in: state.areas, id: id, up: up)
        await perform {
            if isPreview {
                guard let reordered = move.applying(to: state.areas) else { return }
                try updatePreviewWorkspace { $0.areas = reordered }
            } else {
                try await update(["areas", "order", "move"], move)
            }
        }
    }

    func createProject(name: String, areaID: UUID) async -> Bool {
        let id = UUID()
        await perform {
            if isPreview {
                try updatePreviewWorkspace { next in
                    next.projects.append(Project(name: name, areaID: areaID, id: id))
                }
            } else {
                try await update(["projects"], ProjectCreationRequest(id: id, name: name, areaID: areaID))
            }
        }
        return state.projects.contains { $0.id == id }
    }

    func adoptProject(_ projectID: UUID, into areaID: UUID) async {
        await perform {
            if isPreview {
                try updatePreviewWorkspace { next in
                    guard let index = next.projects.firstIndex(where: { $0.id == projectID && $0.areaID == nil }) else { return }
                    next.projects[index].areaID = areaID
                    for chat in next.chats.indices where next.chats[chat].projectID == projectID {
                        next.chats[chat].areaID = areaID
                    }
                }
            } else {
                try await update(["projects", projectID.uuidString, "area"], ProjectAdoptionRequest(areaID: areaID))
            }
        }
    }

    private var chatRoutes: ChatRoutes { ChatRoutes(syncAvailable: syncCursor != nil) }

    func createChat(_ title: String, areaID: UUID?, projectID: UUID?, id: UUID) async -> UUID? {
        let request = ChatRequest(id: id, title: title, projectID: projectID, areaID: areaID)
        if let existing = state.chats.first(where: { $0.id == id }) {
            return request.matches(existing) ? id : nil
        }
        var created: UUID?
        await perform {
            if isPreview {
                try updatePreviewWorkspace { next in
                    next.chats.append(Chat(title: title, role: .task, projectID: projectID, areaID: areaID, id: id))
                }
                created = id
                return
            }
            created = try await chatRoutes.create(request, known: Set(state.chats.map(\.id))) { route in
                let response: AppState = try await authenticated().post(route, body: request)
                apply(response)
                return response.chats
            }
        }
        return created
    }

    private func updatePreviewWorkspace(_ edit: (inout AppState) -> Void) throws {
        var next = state
        edit(&next)
        next.revision += 1
        try AreaPreviewStore()?.save(next)
        apply(next)
    }

    /// Keep failures inside the picker. A successful transport alone does not
    /// confirm the saved selection when another device is editing the same chat.
    func selectModel(_ modelID: UUID, in chatID: UUID, expecting route: ChatModelRoute,
                     previous: UUID?) async throws {
        guard !isWorking, let session = ChatSession(self), route.modelID == modelID,
              route.available(in: state), let index = state.chats.firstIndex(where: { $0.id == chatID }),
              state.chats[index].modelID == previous, state.chats[index].archivedAt == nil else {
            throw ChatModelProblem.changed
        }
        isWorking = true
        defer { isWorking = false }
        if isPreview {
            try updatePreviewWorkspace { $0.chats[index].modelID = modelID }
        } else {
            let request = ChatModelSelection(modelID: modelID, expectedRoute: route, previousModelID: previous)
            let response: AppState = try await authenticated().post(chatRoutes.path(.model, in: chatID), body: request)
            guard ChatSession(self) == session else { throw CancellationError() }
            apply(response)
            guard response.chats.contains(where: { $0.id == chatID && $0.modelID == modelID }) else {
                throw ChatModelProblem.changed
            }
        }
        guard state.chats.contains(where: { $0.id == chatID && $0.modelID == modelID && $0.archivedAt == nil }),
              route.available(in: state) else { throw ChatModelProblem.changed }
        chatRoutesSeen[chatID] = route
    }

    func chooseApproval(_ mode: ApprovalMode, for chat: Chat, confirmed: Bool = false) async {
        guard (mode != .full || confirmed), !isWorking, !isConnectionBusy else { return }
        if !state.chats.contains(where: { $0.id == chat.id }) {
            draftApprovals[chat.id] = mode == .ask ? nil : mode
        } else {
            await perform {
                let change = ChangeApproval(mode: mode, previous: chat.approval?.version, confirmed: confirmed)
                try await update(["chats", chat.id.uuidString, "approval"], change)
                draftApprovals[chat.id] = nil
            }
        }
    }

    func bindCheckFolder(_ choice: ProjectFolderChoice) async -> Bool {
        var saved = false
        await perform {
            let client = try authenticated()
            guard isLocalMode, client.endpoint.isLoopback, choice.device == deviceID else { throw ServerError.invalidAddress }
            let folder: URL
            if let previewHost { folder = previewHost }
            else { folder = URL(fileURLWithPath: try await LocalService.run("workspace-location")) }
            let ticket = try await Task.detached { try choice.stage(in: folder) }.value
            let response: AppState = try await client.post(["projects", choice.project.uuidString, "check-folder"],
                                                          body: BindingChange(ticket: ticket))
            apply(response)
            saved = true
        }
        return saved
    }

    func removeCheckFolder(_ id: UUID, project: UUID) async {
        await perform {
            guard isLocalMode, try authenticated().endpoint.isLoopback else { throw ServerError.invalidAddress }
            try await update(["projects", project.uuidString, "check-folder"], BindingChange(remove: id))
        }
    }

    /// New chats acquire a server version only after creation. Bind an explicit
    /// selection to this exact response, never to another client's later edit.
    private func prepareOperation(chatID: UUID, draftID: UUID, modelID: UUID, approveCloud: Bool) async throws -> ProjectIntent? {
        if let mode = draftApprovals[draftID] {
            let change = ChangeApproval(mode: mode, previous: nil, confirmed: mode == .full)
            let response: AppState = try await authenticated().post(["chats", chatID.uuidString, "approval"], body: change)
            apply(response)
            guard let saved = response.chats.first(where: { $0.id == chatID })?.approval, saved.mode == mode else {
                throw ServerError.invalidResponse
            }
            draftApprovals[draftID] = nil
            if projectSelections[draftID]?.policy == nil { projectSelections[draftID]?.policy = saved.version }
        }
        guard let selection = projectSelections[draftID] else { return nil }
        guard !approveCloud, let chat = state.chats.first(where: { $0.id == chatID }) else { throw ServerError.invalidResponse }
        return try selection.intent(chat: chat, project: project(for: chat), model: state.chatModels.first { $0.id == modelID })
    }

    func send(
        _ message: String, in chatID: UUID, modelID: UUID, approveCloud: Bool,
        attachments: [ChatFileAttachment] = [], draftID: UUID? = nil
    ) async -> Bool {
        var sent = false
        await perform {
            let source = draftID ?? chatID
            guard let route = chatRoutesSeen[source], route.modelID == modelID,
                  approveCloud == !route.kind.isLocal, route.available(in: state),
                  let model = state.chatModels.first(where: { $0.id == modelID }),
                  ChatSendCheck.attachments(attachments, model: model) == nil else {
                throw ChatModelProblem.changed
            }
            if isPreview {
                guard let index = state.chats.firstIndex(where: { $0.id == chatID }) else { return }
                try updatePreviewWorkspace { next in
                    next.chats[index].modelID = modelID
                    next.chats[index].messages.append(Message(message, role: .user, attachments: attachments.map(\.label)))
                }
                sent = true
                return
            }
            let operation = try await prepareOperation(chatID: chatID, draftID: source, modelID: modelID, approveCloud: approveCloud)
            guard route.available(in: state) else { throw ChatModelProblem.changed }
            try await update(
                chatRoutes.path(attachments.isEmpty ? .messages : .attachments, in: chatID),
                MessageRequest(
                    text: message, modelID: modelID, approveCloud: approveCloud,
                    selection: turnSelections[source],
                    cloudPreferenceRevision: approveCloud && turnSelections[source]?.approvePreference == true
                        ? turnSelections[source]?.preferenceRevision : nil,
                    attachments: attachments.isEmpty ? nil : attachments, operation: operation, expectedRoute: route
                )
            )
            projectSelections[source] = nil
            turnSelections[source] = nil
            if source != chatID { chatRoutesSeen[source] = nil }
            sent = true
        }
        return sent
    }

    func archive(_ id: UUID, report: String? = nil) async -> Bool {
        var archived = false
        await perform {
            if isPreview {
                guard let index = state.chats.firstIndex(where: { $0.id == id && $0.archivedAt == nil }) else { return }
                try updatePreviewWorkspace { next in
                    next.chats[index].archivedAt = .now
                    next.chats[index].report = report
                }
                archived = true
                return
            }
            try await update(chatRoutes.path(.archive, in: id), ArchiveRequest(report: report))
            archived = true
        }
        return archived
    }

    func respondToOperation(_ id: UUID, details: OperationDetails, approve: Bool?) async {
        guard let run = state.tasks.first(where: { $0.id == id }), run.status == .waiting,
              run.hasOperations == true || taskProgress?[id]?.operation != nil else { return }
        if let approve {
            guard let decision = details.decision(approve: approve, at: .now) else { return }
            await perform { try await update(["tasks", id.uuidString, "operations", "decision"], decision) }
        } else if [.resume, .verify].contains(details.control(at: .now)), let sequence = details.sequence {
            await resumeWaiting(id, after: sequence)
        }
    }

    func resume(_ id: UUID, after sequence: Int? = nil) async {
        guard state.tasks.first(where: { $0.id == id })?.hasOperations != true,
              taskProgress?[id]?.operation == nil else { return }
        await resumeWaiting(id, after: sequence ?? taskProgress?[id]?.sequence)
    }

    private func resumeWaiting(_ id: UUID, after waiting: Int?) async {
        await perform {
            let query = waiting.map { [URLQueryItem(name: "after", value: String($0))] } ?? []
            try await update(["tasks", id.uuidString, "resume"], EmptyRequest(), query: query)
        }
    }

    func rebindReplyModel(_ id: UUID, to modelID: UUID) async {
        await perform {
            try await update(["tasks", id.uuidString, "model"], ChatModelSelection(modelID: modelID))
        }
    }

    func configureLocalModel(id: UUID, contextLength: Int?, useDefaultContext: Bool) async -> Bool {
        var saved = false
        await perform {
            try await update(["local-models", "profile"], LocalModelProfileForm(
                id: id, contextLength: contextLength, useDefaultContext: useDefaultContext
            ))
            saved = true
        }
        return saved
    }

    func cancel(_ taskID: UUID) async {
        await perform { try await update(["tasks", taskID.uuidString, "cancel"], EmptyRequest()) }
    }

    func saveSettings(modelID: UUID?, preference: String?, reviewModelID: UUID?, clearReviewModel: Bool) async {
        await perform {
            let input = SettingsRequest(
                defaultModelID: modelID, preference: preference,
                reviewModelID: reviewModelID, clearReviewModel: clearReviewModel
            )
            try await update(["settings"], input)
        }
    }

    func saveReplyPreference(_ preference: String) async -> Bool {
        var saved = false
        await perform {
            try await update(["settings"], ReplyPreferenceRequest(preference: preference))
            saved = true
        }
        return saved
    }

    func createInvite() async {
        await perform {
            let result: InviteResponse = try await authenticated().post(["pair", "invites"], body: EmptyRequest())
            newInvite = result.code
        }
    }

    func revokeDevice(_ id: UUID) async {
        await perform {
            let wasCurrent = id == deviceID
            let currentEndpoint = try ServerEndpoint(address)
            let result: AppState = try await authenticated().delete(["devices", id.uuidString])
            if wasCurrent {
                disconnect()
                try CredentialStore.delete(for: currentEndpoint)
            } else {
                apply(result)
            }
        }
    }

}

private struct EmptyRequest: Encodable {}
private struct HealthResponse: Decodable & Sendable { let status: String }
private struct PairRequest: Encodable { let code: String; let name: String }
private struct InviteResponse: Decodable & Sendable { let code: String }
private struct ProjectCreationRequest: Encodable {
    let id: UUID
    let name: String
    let areaID: UUID
}
private struct ProjectAdoptionRequest: Encodable { let areaID: UUID }
private struct ArchiveRequest: Encodable { let report: String? }
private struct ChatGPTAction: Encodable {}
private struct ChatGPTSignIn: Decodable { let url: URL }
private struct ChatGPTSignOut: Decodable { let state: AppState; let revoked: Bool }
private struct ChatModelSelection: Encodable {
    let modelID: UUID
    var expectedRoute: ChatModelRoute?
    var previousModelID: UUID?
}

private struct MessageRequest: Encodable {
    let text: String
    let modelID: UUID
    let approveCloud: Bool
    let selection: TurnSelection?
    let cloudPreferenceRevision: Int?
    let attachments: [ChatFileAttachment]?
    let operation: ProjectIntent?
    let expectedRoute: ChatModelRoute
}
private struct ReplyPreferenceRequest: Encodable { let preference: String }

private struct SettingsRequest: Encodable {
    let defaultModelID: UUID?
    let preference: String?
    let reviewModelID: UUID?
    let clearReviewModel: Bool
}

private struct LocalModelProfileForm: Encodable {
    let id: UUID
    let contextLength: Int?
    let useDefaultContext: Bool
}

enum LocalService {
    static func run(_ command: String, arguments: [String] = []) async throws -> String {
        guard let executable = Bundle.main.url(forResource: "aides-service", withExtension: nil) else {
            throw ServerError.response(status: 404, message: "Use the packaged aides app to start a local server, or start AidesServer manually.")
        }
        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            let output = Pipe()
            process.executableURL = executable
            process.arguments = [command] + arguments
            process.standardOutput = output
            process.standardError = command == "start" ? output : FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard process.terminationStatus == 0 else {
                if command == "start", !message.isEmpty {
                    throw ServerError.response(status: 500, message: message)
                }
                throw ServerError.response(
                    status: 500, message: "The background service could not complete “\(command)”."
                )
            }
            return message
        }.value
    }
}

private struct CloudKeyForm: Encodable {
    let apiKey: String
    let replace: Bool
}

private struct CloudSignInStatus: Decodable {
    let error: String?
}

private struct CloudSignInForm: Encodable { let replace: Bool }

private struct PreviewHost: Decodable { let port: Int; let credential: AccountCredential }
