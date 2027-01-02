import AidesCore
import Foundation
import Observation

/// The value rendered alongside Send. A first-message draft has no server
/// version yet, so only its own successful save may supply one.
struct ChatSubmissionApproval: Equatable {
    let version: UUID?
    let draft: ApprovalMode?
    // The model ID alone does not identify the account or credential
    // generation shown when the user pressed Send.
    var route: ChatModelRoute? = nil
    var changeChoice: UUID? = nil
    var comparison: ChatComparisonGrant? = nil
    var whole: ChatWholeGrant? = nil
    var shared: ChatSharedSubagentGrant? = nil
}

@MainActor
@Observable
final class Workspace {
    let pageReviews = PageReviewBookmarks()
    let fileLocationReviews = FileLocationReviews()
    var state = AppState()
    var acceptsCurrentInput: Bool { state.inputPolicyVersion == AppState.currentInputPolicy }

    static var inputPolicyNotice: String {
        L10n.text("Not sent. Your draft is saved. This host version can’t verify your choices. Update the host before sending.")
    }

    /// The only legacy exception is the dedicated, fail-closed route that
    /// excludes history, other sources and operations. Never infer it.
    func acceptsInput(_ selection: TurnSelection?) -> Bool {
        guard selection?.stagesHostTools != true else { return false }
        if acceptsCurrentInput { return true }
        return state.inputPolicyVersion == nil && selection?.messageOnly == true &&
            selection?.executionTokenLimit == nil &&
            selection?.compatibleWithMessageOnly == true
    }

    private func checkInput(_ selection: TurnSelection?) throws {
        guard selection?.stagesHostTools != true else {
            throw ServerError.response(status: 409, message: TurnSelection.retiredToolsNotice)
        }
        guard acceptsInput(selection) else {
            throw ServerError.response(status: 409, message: Self.inputPolicyNotice)
        }
    }
    let home = HomeAgentClient()
    @ObservationIgnored private var hostSupportsHome = false
    let sourceRevocations = ChatSourceRevocations()
    @ObservationIgnored private var privateExpiry: Task<Void,Never>?
    private(set) var address = ServerEndpoint.localAddress
    let deviceName = Host.current().localizedName ?? "Mac"
    var newInvite: String?
    let isPreview: Bool
    let previewHost: URL?
    @ObservationIgnored private var previewProcess: Process?

    #if DEBUG
    var previewDeviceDescription: DeviceDescription?

    func previewConnection(_ value:WorkspaceConnection) {
        guard isPreview else { return }
        connection = value
        if case .remote(let endpoint) = value.mode { address = endpoint }
        localServerStatus = "Local App Server is disabled."
    }

    /// Bind a synthetic timeline to a dedicated loopback peer. No saved
    /// connection, credential store, subscriptions or service startup.
    func previewPeer(_ peer: ServerClient, cursor: SyncCursor) {
        guard isPreview, client == nil, peer.endpoint.url.host == "127.0.0.1",
              let port = peer.endpoint.url.port, (1024...65535).contains(port), port != 8317,
              let credential = peer.credential, peer.requests != nil else { return }
        address = peer.endpoint.url.absoluteString
        deviceID = credential.deviceID
        client = peer
        syncCursor = cursor
    }

    @ObservationIgnored var testingAppleRegistry: (() -> AppleServiceRegistry)?
    @ObservationIgnored var testingHomeCenter: HomeAgentNotices.Center?
    @ObservationIgnored var testingSubmissionDirectory: URL?
    @ObservationIgnored private var testingConnections: [(ConnectionRequests, Task<Void, Never>)]?

    /// A journal restart can retire several leases within one URLProtocol
    /// fixture. Join their separate polls and requests, including on failure.
    func withTestTransport(_ session: URLSession, _ body: @MainActor () async throws -> Void) async throws {
        guard testingAppleRegistry != nil, testingConnections == nil, client == nil else {
            throw ServerError.invalidAddress
        }
        testingConnections = []
        defer { testingConnections = nil }
        func finish() async {
            stopTestPeer()
            for (lease, poll) in testingConnections ?? [] {
                await poll.value
                await lease.drain()
            }
        }
        do { try await ServerClient.$testSession.withValue(session) { try await body() } }
        catch {
            await finish()
            throw error
        }
        await finish()
    }

    /// Exercise the real subscription and device lifecycle with an isolated
    /// transport and synthetic Apple adapters. Never open a saved connection.
    func activateTestPeer(_ initial: SyncBootstrap, device: UUID, local: Bool = false) throws {
        let endpoint = try ServerEndpoint("https://\(device.uuidString).example.invalid")
        try activateFixture(initial, endpoint: endpoint, credential: AccountCredential(token: "synthetic", deviceID: device), local: local)
    }

    /// Isolated paired desktops may also use the live loopback server behind
    /// the test CA. No restore, persisted pairing, or access to the daily host.
    func activateLoopbackPeer(_ initial: SyncBootstrap, using peer: ServerClient, local: Bool) throws {
        let url = peer.endpoint.url
        guard url.scheme == "https", url.host == "127.0.0.1", let port = url.port,
              (1024...65535).contains(port), port != 8317, let credential = peer.credential else {
            throw ServerError.invalidAddress
        }
        try activateFixture(initial, endpoint: peer.endpoint, credential: credential, local: local)
    }

    /// Subscription polling is independent of the view request lease. Stop
    /// both before a test invalidates its ephemeral URLSession, including
    /// the case where one window outlives its fixture.
    func stopTestPeer() {
        guard testingAppleRegistry != nil else { return }
        disconnect()
    }

    private func activateFixture(_ initial: SyncBootstrap, endpoint: ServerEndpoint,
                                 credential: AccountCredential, local: Bool = false) throws {
        guard !isPreview, previewHost == nil, !hasRestored, client == nil,
              ServerClient.testSession != nil, testingAppleRegistry != nil else {
            throw ServerError.invalidAddress
        }
        hasRestored = true
        connection = WorkspaceConnection(mode: local ? .local : .remote(endpoint.url.absoluteString),
                                         workspaceID: initial.cursor.workspaceID)
        isConnectionBusy = false
        activate(endpoint, credential: credential,
                 state: .init(state: initial.state, sync: WorkspaceSync(initial)))
    }
    #endif

    func stopContextPreview() {
        if let previewProcess, previewProcess.isRunning { previewProcess.terminate() }
        previewProcess = nil
    }
    private(set) var draftApprovals: [UUID: ApprovalMode] = [:]
    let files = DeviceSession()
    var projectSelections: [UUID: ProjectSelection] = [:]
    // Only an explicit removal or a confirmed send releases the restriction.
    // Keep no name, host credential or ticket in this marker. Losing the
    // grant (including a reconnect) must never enable an ordinary send.
    private(set) var nameDrafts = Set<UUID>()
    func invalidateName(in draft: UUID) {
        if turnSelections[draft]?.preferredName != nil { turnSelections[draft] = nil }
    }

    // On disconnect or replacement discard the private draft but keep
    // the marker. Only removal or an exact receipt releases this hold.
    var changeDraftIDs = [UUID: UUID]()
    var changeDrafts = [UUID: ChatAreaChangeDraft]()

    // A reconnect discards proofs, never the fact that the draft depended on
    // them. Keep only a local draft identity, never source content or grants.
    private var retiredSourceDrafts = Set<UUID>()

    func hasRetiredSources(in draft: UUID) -> Bool { retiredSourceDrafts.contains(draft) }

    static var expiredSourcesNotice: String {
        L10n.text("This draft’s references expired. Clear the old selection and review the draft before sending.")
    }

    private func retireSelections(keepingMessageOnly: Bool) {
        var kept: [UUID: TurnSelection] = [:]
        for (draft, selection) in turnSelections {
            if keepingMessageOnly && selection.messageOnly == true && selection.compatibleWithMessageOnly {
                kept[draft] = selection
            } else if !nameDrafts.contains(draft) && changeDraftIDs[draft] == nil {
                retiredSourceDrafts.insert(draft)
            }
        }
        turnSelections = kept
    }

    func clearSources(in draft: UUID) {
        retiredSourceDrafts.remove(draft)
        changeDraftIDs[draft] = nil
        changeDrafts[draft] = nil
        nameDrafts.remove(draft)
        turnSelections[draft] = nil
    }

    func hasRetiredName(in draft: UUID) -> Bool {
        nameDrafts.contains(draft) || turnSelections[draft]?.preferredName != nil
    }

    var turnSelections: [UUID: TurnSelection] = [:] {
        didSet {
            for (draft, choice) in changeDrafts where !choice.baseline.matches(turnSelections[draft]) {
                changeDrafts[draft] = nil
            }
            for (draft, selection) in turnSelections where selection.preferredName != nil {
                nameDrafts.insert(draft)
            }
            // Clearing and then reselecting the very same scope is a new
            // choice. A delayed receipt cannot consume that later decision.
            for (id, pending) in pendingSends {
                if let draft = pending.source,
                   !ChatReviewBaseline(oldValue[draft]).matches(turnSelections[draft]) {
                    pendingSends[id]?.source = nil
                }
            }
        }
    }
    var chatRoutesSeen: [UUID: ChatModelRoute] = [:] {
        didSet {
            for draft in changeDrafts.keys where oldValue[draft] != chatRoutesSeen[draft] {
                changeDrafts[draft] = nil
            }
            for draft in nameDrafts where oldValue[draft] != chatRoutesSeen[draft] {
                invalidateName(in: draft)
            }
        }
    }
    private struct PendingSend {
        let attempt: ChatSubmissionAttempt
        let comparison: Bool
        let retainedDraftDigest: Data?
        // The draft that still owns the one-turn selection. No grant or
        // message content is retained in the receipt tracker.
        var source: UUID?
    }
    private var pendingSends: [UUID: PendingSend] = [:]
    private var submissionJournal: ChatSubmissionJournal?
    private var submissionIDs: [UUID: UUID] = [:]
    private var submissionReadFailed = false
    private(set) var pendingFollowUps: [UUID: ChatFollowUpDelivery] = [:]
    var cloudError: String?
    var error: String?
    var connectionError: String? {
        didSet {
            if connectionError != nil {
                home.disconnect()
                for draft in nameDrafts { invalidateName(in: draft) }
            }
        }
    }
    private(set) var localRecovery: LocalPairingRecovery?
    private(set) var connectionActionError: String?
    var isWorking = false
    var isConnected = false
    var deviceID: UUID?
    private(set) var isConnectionBusy = true
    private(set) var workspaceResetRevision = 0
    /// Also changes on a new lease for the same workspace and device. Keep
    /// navigation intact while readers discard responses from the old lease.
    private(set) var connectionRevision = 0
    private(set) var localServerStatus = "Starting local App Server…"
    private var connection = WorkspaceConnection(mode: .local)
    private var hasLoadedConnection = false
    #if DEBUG
    private let connectionStore = LocalPairingFixture.current?.store ?? WorkspaceConnectionStore.application
    #else
    private let connectionStore = WorkspaceConnectionStore.application
    #endif

    var isLocalMode: Bool { connection.mode.isLocal }
    var hasPendingTransition: Bool { connection.transition != nil }

    // Legacy servers do not advertise pending component operations on
    // running replies. Only they need a watcher seeded by a local decision.
    private var serviceReviews: [UUID: ServiceApprovalReview] = [:]
    private var drafts = ReplyDrafts()
    private(set) var subagentStops = Set<PendingSubagentStop>()
    private(set) var taskProgress: [UUID: TaskProgress]? {
        didSet {
            if !subagentStops.isEmpty {
                subagentStops = subagentStops.filter { $0.isCurrent(in: taskProgress?[$0.taskID]) }
            }
        }
    }
    private(set) var replyOrigins: [UUID: UUID]?
    // The transcript subscribes to changes in drafts and durable messages.
    // Only individual progress rows observe taskProgress on a pure step.
    private var draftOwners: [UUID: TaskProgress]?
    private(set) var componentPublication: ComponentPublication?
    @ObservationIgnored private var syncCursor: SyncCursor?
    private let subscriptions = WorkspaceSubscriptions()
    @ObservationIgnored private var client: ServerClient?
    @ObservationIgnored private var hasRestored = false
    private(set) var finishedInitialRestore = false
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?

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
            if let tx = connection.transition, tx.step == .erasingLocal, let path = tx.localLocation {
                let residue = try await LocalService.run("workspace-residue",arguments:[path])
                switch residue {
                case "empty","missing": throw ConnectionChangeError.legacyAbsent
                case "partial": throw ConnectionChangeError.legacyPartial
                default: throw ConnectionChangeError.legacyRemoval
                }
            }
            if let tx = connection.transition, tx.step == .checkingRemote {
                guard try await LocalService.run("workspace-location") == tx.localLocation else { throw ConnectionChangeError.invalidProgress }
            }
            if hasPendingTransition { try await transition().resume(connection) }
            try await openConfiguredConnection()
        }
    }

    var retainedWorkspaces: [SavedWorkspace] { connection.saved }
    var localWorkspace: SavedWorkspace? { connection.active }
    var pendingRemoval: SavedWorkspace? { connection.pendingRemoval }
    var currentWorkspaceID: UUID? { syncCursor?.workspaceID }

    /// Legacy snapshot transport has no workspace ID to bind a new setup to.
    /// An already saved Aide is an ordinary chat on either transport.
    var offersAide: Bool {
        state.aideChat != nil || (state.supportsAide && currentWorkspaceID != nil)
    }
    var protectedWorkspaces: [String] {
        (connection.saved + [connection.active,connection.pendingRemoval].compactMap { $0 }).map { $0.identity.path }
    }

    func rename(_ item: SavedWorkspace, to name: String) async {
        await connectionOperation(reportWhileConnected:true) {
            guard !hasPendingTransition, let index = connection.saved.firstIndex(of:item), !name.trimmed.isEmpty else { return }
            var next = connection
            next.retained?[index].name = String(name.trimmed.prefix(80))
            try persistConnection(next)
        }
    }

    func removeRetained(_ item: SavedWorkspace) async {
        await connectionOperation(reportWhileConnected:true) {
            try await transition().remove(connection,confirmed:item.identity)
        }
    }

    func switchToLocal(_ item: SavedWorkspace? = nil) async {
        guard !hasPendingTransition else { return }
        await connectionOperation(reportWhileConnected:true) {
            try await loadConnection()
            try await transition().restore(connection,item:item)
            try await openConfiguredConnection()
        }
    }

    /// A confirmation is good for one reviewed target, never for the next
    /// startup or for another workspace selected while the alert was open.
    func recoverLocalPairing(_ request: LocalPairingRecovery) async {
        guard previewHost == nil, request == localRecovery, !hasPendingTransition else { return }
        await connectionOperation(reportWhileConnected: true) {
            guard hasLoadedConnection, localRecovery == request else { throw ConnectionChangeError.invalidProgress }
            localRecovery = nil
            if let item = request.retained {
                guard !isLocalMode, item.id == request.identity.id else { throw ConnectionChangeError.workspaceChanged }
                try await transition(recovery: request.identity).restore(connection, item: item)
                if let old = item.account, old != connection.account { try? CredentialStore.discard(transitionID: old) }
                try await openConfiguredConnection()
            } else {
                guard isLocalMode, !isConnected else { throw ConnectionChangeError.invalidProgress }
                try await openLocal(recovery: request.identity)
            }
        }
    }

    func switchToRemote(address requestedAddress: String, code: String, name: String, choice: WorkspaceChoice) async {
        guard !hasPendingTransition else { return }
        await connectionOperation(reportWhileConnected:true) {
            try await loadConnection()
            let endpoint = try ServerEndpoint(requestedAddress)
            guard !endpoint.isLoopback else { throw ConnectionChangeError.enterRemoteAddress }
            guard !code.trimmed.isEmpty else { throw ConnectionChangeError.enterPairingCode }
            let previous = connection
            do {
                try await transition(pairCode:code.trimmed,name:name).switchRemote(connection,from:address,
                    to:endpoint.url.absoluteString,choice:choice)
            } catch {
                if !hasPendingTransition && !isConnected {
                    try await WorkspaceRecoveryError.propagate(error) { try await openConfiguredConnection() }
                }
                throw error
            }
            if previous.account == nil, case .remote(let remote) = previous.mode {
                try? CredentialStore.delete(for:ServerEndpoint(remote))
            }
            try await connectSavedRemote(endpoint)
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
        if next.transition == nil && (next.mode != connection.mode || next.account != connection.account) {
            disconnect()
            workspaceResetRevision += 1
        }
        connection = next
        if next.transition != nil { home.disconnect() }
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
        defer {
            isConnectionBusy = false
            synchronizeHome()
        }
        do {
            let lock = try connectionStore.lock()
            defer { close(lock) }
            if hasLoadedConnection, try connectionStore.load() != connection { throw ConnectionChangeError.invalidProgress }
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

    private func inspectLocal(_ path: String, _ check: String) async throws -> WorkspaceIdentity {
        let value = try await LocalService.run("workspace-identity", arguments:[path,check])
        let identity = try JSONDecoder().decode(WorkspaceIdentity.self,from:Data(value.utf8))
        guard identity.path == path else { throw ConnectionChangeError.workspaceChanged }
        return identity
    }

    private func transition(pairCode: String = "", name: String = "", recovery: WorkspaceIdentity? = nil) -> WorkspaceTransition {
        WorkspaceTransition(save:persistConnection, inspect:inspectLocal, stop:{ location in
            if location != nil { self.disconnect() }
            try await self.disableLocalServer(location:location)
        }, start:{ item,id in
            if let item {
                if !self.connection.mode.isLocal {
                    _ = try await LocalService.run("select-retained",arguments:[item.identity.path])
                }
            } else {
                _ = try await LocalService.run("prepare-fresh",arguments:[id.uuidString])
            }
            do {
                let (opened,_,_,_) = try await self.prepareLocal(item, account:id, adoptLegacy:false, recovery:recovery)
                return opened
            } catch ConnectionChangeError.authorizationRevoked(local: true) {
                // A failed switch can finish rolling back its journal while
                // leaving the previous desktop signed out. A retained restore
                // instead returns to the remote workspace pending review.
                if let item, self.isLocalMode, self.connection.transition?.step == .verifying { return item }
                throw ConnectionChangeError.authorizationRevoked(local: true)
            }
        }, verify:{ address,id in
            let endpoint = try ServerEndpoint(address)
            let (_,baseline) = try await self.verifyPairing(pairCode,name:name,endpoint:endpoint) {
                try CredentialStore.stage($0,transitionID:id)
            }
            guard let identity = baseline.sync?.cursor.workspaceID else { throw ConnectionChangeError.invalidProgress }
            return identity
        }, discard:{ try CredentialStore.discard(transitionID:$0) }, erase:{ identity in
            _ = try await LocalService.run("erase-workspace",arguments:[identity.path,identity.proof])
        }, clearBookmark:{ item in
            if let device = item.pairedID {
                try LocalKeychain(service:"org.typogalaxy.aides.device-folders")
                    .delete(account:item.id.uuidString + "/" + device.uuidString)
            }
        }, store:connectionStore)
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

    private func prepareLocal(_ item: SavedWorkspace?, account: UUID, adoptLegacy: Bool, opening: Bool = false,
                              recovery: WorkspaceIdentity? = nil) async throws
        -> (SavedWorkspace, AccountCredential, WorkspaceSubscriptions.Baseline, ServerEndpoint) {
        localServerStatus = "Starting local App Server…"
        let endpoint = try await configuredLocalEndpoint()
        let path = try await LocalService.run("workspace-location")
        guard endpoint.isLoopback, recovery == nil || recovery?.path == path else {
            throw ConnectionChangeError.workspaceChanged
        }
        var pairing = recovery.map(LocalPairing.ownerConfirmed) ?? .reconnect
        var item = item
        if let saved = item {
            guard saved.identity.path == path else { throw ConnectionChangeError.workspaceChanged }
            if opening {
                item = try await transition().checked(saved,"inspect",stage:"startup")
            } else {
                guard try await inspectLocal(path,"inspect") == saved.identity else { throw ConnectionChangeError.invalidProgress }
            }
        } else if recovery == nil, !opening || (adoptLegacy && connection.workspaceID == nil) {
            let created = try await LocalService.run("initialize-local", arguments: [path])
            if !created.isEmpty {
                pairing = .firstCreation(try JSONDecoder().decode(WorkspaceIdentity.self, from: Data(created.utf8)))
            }
        }
        _ = try await LocalService.run("start")
        try await waitForLocalService(ServerClient(endpoint:endpoint))
        let identity = try await inspectLocal(path,"inspect")
        guard item == nil || item?.identity == identity,
              !opening || connection.workspaceID == nil || connection.workspaceID == identity.id,
              !opening || !connection.saved.contains(where: { $0.id == identity.id }),
              connection.pendingRemoval?.id != identity.id else { throw ConnectionChangeError.invalidProgress }
        localServerStatus = "Local App Server is running."
        var opened = item ?? SavedWorkspace(identity:identity,name:deviceName,owner:deviceName,lastUsed:.now,
                                            account:opening ? connection.account : nil)
        let previous = opened.account
        let credential: AccountCredential
        let initial: WorkspaceSubscriptions.Baseline
        do {
            (credential, initial) = try await pairing.open(identity: identity, expectedDevice: opened.pairedID, read: {
                guard previous != nil || adoptLegacy else { return nil }
                #if DEBUG
                if let fixture = LocalPairingFixture.current { return fixture.credential }
                #endif
                return try CredentialStore.read(account: previous, endpoint: endpoint)
            }, reconnect: { current in
                let service = ServerClient(endpoint:endpoint, credential:current)
                return try await WorkspaceSubscriptions.Source.server(service).connect()
            }, enroll: {
                try Task.checkCancellation()
                let code = try await LocalService.run("invite-local", arguments: [path, identity.proof])
                return try await verifyPairing(code, name:deviceName, endpoint:endpoint, expected: identity.id) {
                    try CredentialStore.stage($0, transitionID:account)
                    opened.account = account
                }
            })
        } catch ConnectionChangeError.authorizationRevoked(local: true) {
            if isConnected && isLocalMode { pairingRevoked() }
            if isLocalMode {
                localRecovery = LocalPairingRecovery(identity: identity)
            } else if let saved = connection.saved.first(where: { $0.id == identity.id }) {
                localRecovery = LocalPairingRecovery(identity: identity, retained: saved)
            }
            throw ConnectionChangeError.authorizationRevoked(local: true)
        }
        guard initial.sync?.cursor.workspaceID == identity.id else { throw ConnectionChangeError.invalidProgress }
        if opened.account == nil {
            try CredentialStore.stage(credential,transitionID:account)
            opened.account = account
        }
        opened.pairedID = credential.deviceID
        return (opened,credential,initial,endpoint)
    }

    private func openLocal(recovery: WorkspaceIdentity? = nil) async throws {
        let previous = connection.account
        let legacy = connection.active == nil && connection.account == nil
        let (opened,credential,initial,endpoint) = try await prepareLocal(connection.active,account:UUID(),adoptLegacy:legacy,
                                                                         opening:true,recovery:recovery)
        var updated = connection
        updated.active = opened
        updated.workspaceID = opened.id
        updated.account = opened.account
        if updated != connection { try persistConnection(updated) }
        if let previous, previous != opened.account { try? CredentialStore.discard(transitionID:previous) }
        if legacy { try? CredentialStore.delete(for:endpoint) }
        activate(endpoint,credential:credential,state:initial)
    }

    private func connectSavedRemote(_ endpoint: ServerEndpoint) async throws {
        guard let credential = try CredentialStore.read(account:connection.account,endpoint:endpoint) else {
            throw ConnectionChangeError.enterPairingCode
        }
        do {
            try await connect(endpoint, credential: credential)
        } catch let failure as ServerError where failure.isUnauthorized {
            // Keep the authorization status so automatic reconnect stays off.
            throw ServerError.response(status: 401, message: ConnectionChangeError.authorizationRevoked(local: false).localizedDescription)
        }
    }

    private func scheduleRemoteReconnect() {
        guard !isConnected, !hasPendingTransition, case .remote(let address) = connection.mode,
              let endpoint = try? ServerEndpoint(address),
              (try? CredentialStore.read(account:connection.account,endpoint:endpoint)) != nil else { return }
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
        if previewHost == nil, let failure = try? await LocalService.run("startup-failure") {
            switch failure {
            case "codesigning": throw ConnectionChangeError.localServiceSigning
            case "unloaded": throw ConnectionChangeError.localServiceUnloaded
            default: break
            }
        }
        throw ConnectionChangeError.localServiceStillStarting
    }

    private func verifyPairing(
        _ code: String, name: String, endpoint: ServerEndpoint, expected: UUID? = nil,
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
            if let expected, initial.sync?.cursor.workspaceID != expected { throw ConnectionChangeError.workspaceChanged }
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
        if previewHost == nil, let expected = connection.workspaceID, initial.sync?.cursor.workspaceID != expected {
            throw ConnectionChangeError.invalidProgress
        }
        activate(endpoint, credential: credential, state: initial)
    }

    private func activate(_ endpoint: ServerEndpoint, credential: AccountCredential,
                          state initial: WorkspaceSubscriptions.Baseline) {
        let service = ServerClient(endpoint: endpoint, credential: credential)
        replaceSession(service, with: initial)
        deviceID = credential.deviceID
        restoreSubmissions(device: credential.deviceID)
        address = endpoint.url.absoluteString
        isConnected = true
        if !isPreview && previewHost == nil { DesktopLocalization.shared.workspaceActivated() }
        localRecovery = nil
        connectionError = nil
        connectionRevision += 1
        synchronizeHome()
        subscribe(service, after: initial.sync)
        if previewHost == nil, !isPreview, let id = currentWorkspaceID {
            // start stops the old poller, bridge and scoped file access first.
            files.start(self,id:id,device:credential.deviceID)
        } else if previewHost == nil, !isPreview {
            files.stop()
        }
    }

    /// The view lease (not the unscoped long-poll client) authenticates all
    /// Home calls, including clicks and notification delivery receipts.
    private func synchronizeHome() {
        guard hostSupportsHome, isConnected, connectionError == nil, !hasPendingTransition,
              let workspaceID = currentWorkspaceID, let deviceID, let client else {
            if home.supported { home.disconnect() }
            return
        }
        if home.supported {
            home.observe(state.revision)
            return
        }
        var systemNotices = !isPreview && previewHost == nil
        var notices = HomeAgentNotices.disabled
        #if DEBUG
        systemNotices = systemNotices && testingAppleRegistry == nil && ServerClient.testSession == nil
        if testingAppleRegistry != nil, ServerClient.testSession != nil, let testingHomeCenter {
            notices = .platform(testingHomeCenter)
        }
        #endif
        if systemNotices { notices = .system }
        home.connect(workspaceID: workspaceID, deviceID: deviceID, revision: state.revision,
                     api: .server(client), notices: notices)
        if systemNotices { RecordNotifications.shared.homeConnected(self) }
    }

    private func subscribe(_ service: ServerClient, after sync: WorkspaceSync?) {
        let poll = subscriptions.start(using: .server(service), after: sync,
                            state: { [weak self] in self?.state },
                            revision: { [weak self] in self?.state.revision }) { [weak self] in
            self?.receive($0)
        }
        #if DEBUG
        if let lease = client?.requests { testingConnections?.append((lease, poll)) }
        #endif
    }

    private func replaceSession(_ service: ServerClient, with initial: WorkspaceSubscriptions.Baseline) {
        // A journal restart can leave an unsent draft in its window. Retain
        // only a restriction with no grants, on the very same paired host.
        // The composer must check the new host options before enabling Send.
        home.disconnect()
        hostSupportsHome = initial.sync?.supportsHomeAgent == true
        let sameHost = service.endpoint.url == client?.endpoint.url && service.credential?.deviceID == deviceID &&
            currentWorkspaceID == initial.sync?.cursor.workspaceID
        serviceReviews.values.forEach { $0.discard() }
        serviceReviews.removeAll()
        client?.requests?.invalidate()
        var next = service
        next.requests = ConnectionRequests { [weak self] in self?.receive(.revoked) }
        client = next
        draftApprovals.removeAll()
        projectSelections.removeAll()
        retireSelections(keepingMessageOnly: sameHost)
        // The still-mounted editor won't present an unchanged model again.
        // Keep what was actually shown, including a stale route so that a
        // different recipient requires re-selection. No source grant survives.
        if !sameHost || currentWorkspaceID == nil || deviceID == nil {
            chatRoutesSeen = chatRoutesSeen.filter {
                turnSelections[$0.key] != nil && $0.value.available(in: initial.state)
            }
        }
        newInvite = nil
        drafts = ReplyDrafts()
        taskProgress = initial.sync?.progress
        replyOrigins = initial.sync?.origins
        componentPublication = initial.sync?.components
        syncCursor = initial.sync?.cursor
        draftOwners = taskProgress?.filter { $0.value.status == .running }
        installProjection(initial.state)
    }

    private func disconnect() {
        hostSupportsHome = false
        home.disconnect()
        files.stop()
        localRecovery = nil
        draftApprovals.removeAll()
        projectSelections.removeAll()
        retireSelections(keepingMessageOnly: false)
        chatRoutesSeen.removeAll()
        cloudError = nil
        subscriptions.stop()
        serviceReviews.values.forEach { $0.discard() }
        serviceReviews.removeAll()
        client?.requests?.invalidate()
        if client != nil { connectionRevision += 1 }
        client = nil
        submissionJournal = nil
        submissionIDs.removeAll()
        submissionReadFailed = false
        drafts = ReplyDrafts()
        taskProgress = nil
        replyOrigins = nil
        componentPublication = nil
        syncCursor = nil
        draftOwners = nil
        deviceID = nil
        privateExpiry?.cancel()
        state = AppState()
        newInvite = nil
        isConnected = false
        connectionError = nil
    }

    private func receive(_ update: WorkspaceSubscriptions.Update) {
        switch update {
        case .baseline(let initial):
            guard let client, let credential = client.credential else { return }
            if let expected = connection.workspaceID ?? currentWorkspaceID, initial.sync?.cursor.workspaceID != expected {
                disconnect()
                workspaceResetRevision += 1
                connectionError = ConnectionChangeError.invalidProgress.localizedDescription
                return
            }
            if let previous = syncCursor, let next = initial.sync?.cursor,
               previous.workspaceID == next.workspaceID, previous.generation == next.generation,
               next.position >= previous.position {
                hostSupportsHome = initial.sync?.supportsHomeAgent == true
                apply(initial.state)
                componentPublication = initial.sync?.components
                syncCursor = next
                taskProgress = initial.sync?.progress
                replyOrigins = initial.sync?.origins
                draftOwners = taskProgress?.filter { $0.value.status == .running }
            } else {
                // Rollback or a new log retires every connection-scoped
                // service, even if both the address and device are unchanged.
                activate(client.endpoint, credential: credential, state: initial)
            }
            connectionError = nil
        case .merged(let merge):
            if let next = merge.state { apply(next) }
            if componentPublication != merge.sync.components { componentPublication = merge.sync.components }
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
            return
        case .interrupted:
            privateExpiry?.cancel()
            state.expirePrivateReplies(through:.distantFuture)
            serviceReviews.values.forEach { $0.discard() }
            connectionError = "Connection interrupted. Reconnecting to the server…"
        case .revoked:
            pairingRevoked()
        }
        synchronizeHome()
    }

    private func pairingRevoked() {
        disconnect()
        pendingSends.removeAll()
        pendingFollowUps.removeAll()
        workspaceResetRevision += 1
        if isLocalMode, let item = connection.active { localRecovery = LocalPairingRecovery(identity: item.identity) }
        connectionError = ConnectionChangeError.authorizationRevoked(local: isLocalMode).localizedDescription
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
        if !serviceReviews.isEmpty {
            for (id, review) in serviceReviews where !newState.tasks.contains(where: { $0.id == id && $0.isPendingReply }) {
                review.discard()
                serviceReviews[id] = nil
            }
        }
        drafts.discardStopped(in: newState)
        installProjection(newState)
        home.observe(newState.revision)
    }

    private func installProjection(_ projection: AppState) {
        privateExpiry?.cancel()
        var next = projection
        let deadline = next.expirePrivateReplies()
        state = next
        guard let deadline else { return }
        // Capture only the time, never a copy of a private message.
        privateExpiry = Task { [weak self] in
            var pending: Date? = deadline
            while let expiry = pending {
                do { try await Task.sleep(for:.seconds(max(0,min(900,expiry.timeIntervalSinceNow)))) }
                catch { return }
                guard !Task.isCancelled else { return }
                pending = self?.state.expirePrivateReplies(through:max(.now,expiry))
            }
        }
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

    private func requireCurrentSession(_ session: ServerClient) throws {
        try Task.checkCancellation()
        guard let client, session.belongsToSameLease(as: client) else { throw CancellationError() }
    }

    private func update<Body: Encodable & Sendable>(_ route: [String], _ body: Body,
                                                   query: [URLQueryItem] = []) async throws {
        let session = try authenticated()
        let newState: AppState = try await session.post(route, body: body, query: query)
        try requireCurrentSession(session)
        apply(newState)
    }

    func signInToChatGPT(replacing connection: CloudConnection?) async -> Bool {
        guard let session = cloudSession, !isPreview, !isWorking else { return false }
        cloudError = nil
        do {
            try CloudCredentialTarget.check(connection, for: .chatGPTSubscription, in: state)
            let client = try authenticated()
            guard let requests = client.requests else { return false }
            let result = try await requests.run {
                try await ChatGPTBrowserSignIn.server(client).signIn(replacing: connection)
            }
            guard !Task.isCancelled, cloudSession == session else { return false }
            apply(result)
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled, cloudSession == session else { return false }
            cloudError = error.localizedDescription
            return false
        }
    }

    func refreshChatGPTModels(_ connection: CloudConnection) async {
        _ = await cloudAction {
            guard !isPreview else { return }
            try CloudCredentialTarget.check(connection, for: .chatGPTSubscription, in: state)
            try await update(["models", "chatgpt", "refresh"], ChatGPTAction(), query: CloudCredentialTarget(connection).query)
        }
    }

    func completePreviewChatGPTSignIn(replacing: Bool) async -> Bool {
        guard isPreview else { return false }
        return await cloudAction {
            try savePreviewCloudConnection(.chatGPTSubscription, replacing: replacing)
        }
    }

    func saveCloudKey(method: CloudConnectionMethod, form: CloudKeyForm) async -> Bool {
        await cloudAction {
            let current = state.cloudConnections?.first { $0.method == method }.map(CloudCredentialTarget.init)
            guard method != .chatGPTSubscription, current?.id == form.expectedID,
                  current?.revision == form.expectedRevision else {
                throw StorageError("The connection changed. Refresh the list and try again.")
            }
            if isPreview {
                guard form.apiKey.count >= 4 else {
                    throw StorageError("Use at least four characters for a preview key.")
                }
                try savePreviewCloudConnection(method, replacing: form.replace)
            } else {
                do {
                    try await update(["models", "cloud", method.rawValue, "key"], form)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw StorageError(CloudKeyForm.failure(error))
                }
            }
        }
    }

    private func savePreviewCloudConnection(_ method: CloudConnectionMethod, replacing: Bool) throws {
        let exists = state.cloudConnections?.contains(where: { $0.method == method }) == true
        guard exists == replacing else { throw StorageError("The connection changed. Refresh the list and try again.") }
        CloudPreviewData.save(method, to: &state)
    }

    func enableCloudConnection(_ connection: CloudConnection) async -> Bool {
        await cloudAction {
            try CloudCredentialTarget.check(connection, for: connection.method, in: state)
            let id = connection.id
            let query = CloudCredentialTarget(connection).query
            if isPreview {
                guard state.enableCloudConnection(id) else { throw StorageError("The connection is no longer available.") }
            } else {
                try await update(["models", "cloud", id.uuidString, "enable"], ChatGPTAction(), query: query)
            }
        }
    }

    func removeCloudConnection(_ connection: CloudConnection) async -> Bool {
        await cloudAction {
            try CloudCredentialTarget.check(connection, for: connection.method, in: state)
            let id = connection.id
            let query = CloudCredentialTarget(connection).query
            if isPreview {
                state.cloudConnections?.removeAll { $0.id == id }
                state.models.removeAll { $0.connectionID == id }
            } else if connection.method == .chatGPTSubscription {
                let session = try authenticated()
                let result: ChatGPTSignOut = try await session.delete(["models", "chatgpt"], query: query)
                try requireCurrentSession(session)
                apply(result.state)
                if !result.revoked {
                    cloudError = "Signed out of this workspace. OpenAI did not confirm revocation. You can disconnect Aides in ChatGPT Settings."
                }
            } else {
                let session = try authenticated()
                let result: AppState = try await session.delete(["models", "cloud", id.uuidString], query: query)
                try requireCurrentSession(session)
                apply(result)
            }
        }
    }

    private func cloudAction(_ operation: () async throws -> Void) async -> Bool {
        guard !isWorking, cloudSession != nil else { return false }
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
        if input.expected != nil { try await submitSettings(route, input) }
        else { try await update(route, input) }
    }

    /// A competing edit or a lost receipt must never cause a second write.
    /// Reconcile through the original lease and let the editor merge the result.
    private func submitSettings<Body: Encodable & Sendable>(_ route: [String], _ input: Body) async throws {
        let session = try authenticated()
        do {
            try await update(route, input)
        } catch {
            try requireCurrentSession(session)
            if (error as? ServerError)?.isUnauthorized == true {
                receive(.revoked)
            } else if let latest: AppState = try? await session.get(["state"]) {
                try requireCurrentSession(session)
                apply(latest)
            }
            throw error
        }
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

    func updateArea(id: UUID, name: String, icon: AreaIcon, tint: AreaTint = .monochrome,
                    expected: Area? = nil) async -> Area? {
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
                var input = AreaDetails(name: name, icon: icon, tint: tint)
                input.expected = expected
                try await submitArea(["areas", id.uuidString], input)
            }
            saved = state.areas.first { $0.id == id }
            if let saved {
                recordAreaAppearance(saved, icon: expected?.icon == icon ? saved.icon : icon,
                                     tint: expected?.tint == tint ? saved.tint : tint)
            }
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

    func createAide(_ request: AideSetup) async throws -> Chat {
        guard let session = ChatSession(self), request.workspaceID == currentWorkspaceID,
              state.supportsAide else { throw CancellationError() }
        if let chat = state.aideChat { return chat }
        guard AideSetup.validName(request.name), request.expectedRoute.available(in: state) else {
            throw ChatModelProblem.changed
        }
        let response: AppState = try await authenticated().post(["aide"], body: request)
        guard session == ChatSession(self), request.workspaceID == currentWorkspaceID else { throw CancellationError() }
        guard let saved = response.aideChat, saved.areaID == nil, saved.projectID == nil, saved.archivedAt == nil else {
            throw ServerError.invalidResponse
        }
        apply(response)
        guard let chat = state.aideChat, chat.id == saved.id else { throw CancellationError() }
        return chat
    }

    func createChat(_ request: ChatRequest) async -> UUID? {
        let id = request.id
        if let existing = state.chats.first(where: { $0.id == id }) {
            return request.matches(existing) ? id : nil
        }
        var created: UUID?
        await perform {
            if isPreview {
                try updatePreviewWorkspace { next in
                    next.chats.append(Chat(title: request.title, role: .task, projectID: request.projectID,
                                           areaID: request.areaID, id: id))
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
        await chooseApprovalChoice(.mode(mode), for: chat, confirmed: confirmed)
    }

    func chooseApprovalChoice(_ choice: ChatApprovalChoice, for chat: Chat, confirmed: Bool = false) async {
        guard (!choice.needsConfirmation || confirmed), !isWorking, !isConnectionBusy,
              ChatApprovalChoice.options(for: chat).contains(choice) else { return }
        if !state.chats.contains(where: { $0.id == chat.id }) {
            draftApprovals[chat.id] = choice == .project ? nil : choice.checkMode
        } else {
            await perform {
                _ = try await saveApproval(choice, chatID: chat.id, previous: chat.approval?.version, confirmed: confirmed)
                draftApprovals[chat.id] = nil
            }
        }
    }

    private func saveApproval(_ choice: ChatApprovalChoice, chatID: UUID, previous: UUID?,
                              confirmed: Bool) async throws -> ApprovalSetting {
        let session = try authenticated()
        let change = ChangeApproval(mode: choice.checkMode, previous: previous, confirmed: confirmed,
                                    followsProjectAccess: choice == .project)
        let response: AppState = try await session.post(["chats", chatID.uuidString, "approval"], body: change)
        try requireCurrentSession(session)
        apply(response)
        guard let saved = response.chats.first(where: { $0.id == chatID })?.approval,
              saved.version != previous, saved.mode == choice.checkMode,
              state.chats.first(where: { $0.id == chatID && $0.archivedAt == nil })?.approval == saved else {
            throw ServerError.invalidResponse
        }
        guard (saved.followsProjectAccess == true) == (choice == .project) else {
            throw ServerError.response(status: 426, message: "Update Aides on the workspace host.")
        }
        return saved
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

    func bindRemoteCheckFolder(_ selected: ReadyResource, for scope: ResourceScope) async {
        await perform {
            guard !isLocalMode, selected.requester == deviceID, selected.scope == scope,
                  selected.scope.target == files.board.host, scope.purpose == "project",
                  let project = UUID(uuidString: scope.fields.text("project")),
                  let current = state.projects.first(where: { $0.id == project }),
                  current.areaID?.uuidString == scope.fields.text("area"),
                  current.checkBinding?.id.uuidString == scope.fields["previous"]?.stringValue
            else { throw ServerError.invalidResponse }
            do {
                try await update(["projects", project.uuidString, "check-folder"], BindingChange(ticket: selected.id))
            } catch {
                throw ServerError.response(status: 409, message: ResourceNotice.message(error))
            }
        }
    }

    func removeCheckFolder(_ id: UUID, project: UUID) async {
        await perform {
            guard state.projects.first(where: { $0.id == project })?.checkBinding?.id == id
            else { throw ServerError.invalidResponse }
            try await update(["projects", project.uuidString, "check-folder"], BindingChange(remove: id))
        }
    }

    func submissionApproval(for chat: Chat) -> ChatSubmissionApproval {
        let current = state.chats.first { $0.id == chat.id } ?? chat
        return .init(version: current.approval?.version, draft: draftApprovals[chat.id],
                     route: chatRoutesSeen[chat.id], changeChoice: changeDraftIDs[chat.id])
    }

    private func prepareOperation(chatID: UUID, draftID: UUID, modelID: UUID, approveCloud: Bool,
                                  approval: ChatSubmissionApproval) async throws -> (ProjectIntent?, UUID?) {
        let conflict = ServerError.response(status: 409, message: L10n.text("Chat permissions changed. Review them before sending again."))
        guard let chat = state.chats.first(where: { $0.id == chatID }),
              chat.approval?.version == approval.version, draftApprovals[draftID] == approval.draft else { throw conflict }
        var version = approval.version
        if let mode = approval.draft {
            let saved = try await saveApproval(.mode(mode), chatID: chatID, previous: nil, confirmed: mode == .full)
            version = saved.version
            draftApprovals[draftID] = nil
            if projectSelections[draftID]?.policy == nil { projectSelections[draftID]?.policy = saved.version }
        }
        guard let selection = projectSelections[draftID] else { return (nil, version) }
        guard !approveCloud, let current = state.chats.first(where: { $0.id == chatID }),
              current.approval?.version == version else { throw conflict }
        let intent = try selection.intent(chat: current, project: project(for: current),
                                          model: state.chatModels.first { $0.id == modelID })
        return (intent, version)
    }

    private func localSoloNotice() -> String {
        return L10n.text("Draft kept. This host couldn’t confirm a reply from just the local model. Check the connection or update the host.")
    }

    /// Every host with implicit local teams advertised them from the same
    /// capability check in context/options. Only unversioned older hosts
    /// need a probe. It contains no draft, conversation text or file content.
    private func localSoloAction(_ session: ServerClient, chat: Chat, source: UUID,
                                 input: MessageRequest) async throws -> ChatRoutes.Action? {
        guard input.expectedRoute.kind == .mlx, input.selection == nil,
              input.attachments == nil, input.operation == nil, input.targetDevice == nil else { return nil }
        if state.supportsLocalSolo { return .localReply }
        let options: ContextOptions
        do {
            options = try await session.post(["context", "options"], body: OptionsRequest(chat))
        } catch is CancellationError { throw CancellationError() }
        catch { throw ServerError.response(status: 409, message: localSoloNotice()) }
        try requireCurrentSession(session)
        guard let current = state.chats.first(where: { $0.id == chat.id }), current.archivedAt == nil,
              current.areaID == chat.areaID, current.projectID == chat.projectID,
              chatRoutesSeen[source] == input.expectedRoute, input.expectedRoute.available(in: state),
              turnSelections[source] == nil, files.targets[source] == nil, projectSelections[source] == nil
        else { throw ChatModelProblem.changed }
        switch (options.subagentVersion, options.sharedSubagentVersion) {
        // Hosts before teams and the first explicitly reviewed builds
        // both preserve nil selection without automatic delegation.
        // Continuing teams require a current host with /local-reply.
        case (nil, nil), (1, 1): return .messages
        default:
            throw ServerError.response(status: 409,
                message: localSoloNotice())
        }
    }

    private var submissionDirectory: URL? {
        guard !isPreview, previewHost == nil else { return nil }
        #if DEBUG
        if let testingSubmissionDirectory { return testingSubmissionDirectory }
        guard testingAppleRegistry == nil, ServerClient.testSession == nil, LocalPairingFixture.current == nil else { return nil }
        #endif
        // Only a normal, opened application connection owns this root.
        guard hasLoadedConnection else { return nil }
        return FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Aides Desktop", directoryHint: .isDirectory)
    }

    private func restoreSubmissions(device: UUID) {
        submissionJournal = nil
        submissionIDs.removeAll()
        submissionReadFailed = false
        guard let directory = submissionDirectory else { return }
        guard let workspace = currentWorkspaceID else {
            submissionReadFailed = true
            return
        }
        submissionJournal = ChatSubmissionJournal(directory: directory, workspace: workspace, device: device)
        refreshSubmissionIDs()
    }

    private func refreshSubmissionIDs() {
        guard let journal = submissionJournal else { return }
        do {
            submissionIDs = try journal.load()
            submissionReadFailed = false
        } catch {
            submissionReadFailed = true
        }
    }

    private static var submissionStorageNotice: String {
        L10n.text("Couldn’t update delivery checks on this Mac. Check local storage and the chat before sending again.")
    }

    private func changeSubmission(_ chat: UUID, expected: UUID?, to request: UUID?) throws {
        guard let journal = submissionJournal else { return }
        guard journal.workspace == currentWorkspaceID, journal.device == deviceID else { throw CancellationError() }
        do {
            submissionIDs = try journal.replace(chat: chat, expected: expected, with: request)
            submissionReadFailed = false
        } catch {
            refreshSubmissionIDs()
            throw ServerError.response(status: 409, message: Self.submissionStorageNotice)
        }
    }

    @discardableResult
    private func releaseSubmission(_ chat: UUID, request: UUID) -> Bool {
        guard pendingSubmission(in: chat)?.request == request else { return false }
        do { try changeSubmission(chat, expected: request, to: nil) }
        catch {
            self.error = Self.submissionStorageNotice
            return false
        }
        if pendingSends[chat]?.attempt.requestID == request { pendingSends[chat] = nil }
        return true
    }

    private func submitMessage(in id: UUID, from source: UUID, _ input: MessageRequest,
                               baseline: ChatReviewBaseline,
                               comparison: ChatComparisonGrant?, whole: ChatWholeGrant?,
                               shared: ChatSharedSubagentGrant?,
                               changeChoice: UUID?) async throws {
        let session = try authenticated()
        guard let device = session.credential?.deviceID, let chat = state.chats.first(where: { $0.id == id }) else {
            throw ServerError.invalidResponse
        }
        // A fresh approval changes its nonce, not the identity of a pending
        // submission. Read back the original receipt before attempting a POST.
        var identity = input
        identity.sensitiveReply = nil
        // A policy change cannot hide a receipt for an earlier ambiguous
        // send. The server still binds the exact version to the request ID.
        identity.expectedApproval = nil
        let next = try ChatSubmissionAttempt(workspace: currentWorkspaceID, device: device, chat: chat, body: identity)
        let labels = input.attachments?.map(\.label) ?? []
        func reconcile(_ attempt: ChatSubmissionAttempt) async throws -> Bool {
            // A reconnect may already have delivered the original receipt.
            if let pending = pendingSubmission(in: id), pending.request == attempt.requestID, pending.receipt != nil {
                releaseSubmission(id, request: attempt.requestID)
                return true
            }
            let latest: AppState = try await session.get(["state"])
            try requireCurrentSession(session)
            apply(latest)
            switch attempt.readback(in: latest, text: input.text, labels: labels) {
            case .accepted:
                releaseSubmission(id, request: attempt.requestID)
                return true
            case .missing:
                return false
            case .uncertain:
                throw ServerError.response(status: 409, message: L10n.text("A similar message appeared. Check the conversation before sending again."))
            }
        }
        var attempt = next
        if let previous = pendingSends[id]?.attempt, previous.matches(next),
           pendingSubmission(in: id)?.request == previous.requestID {
            if try await reconcile(previous) { return }
            attempt = previous
        } else if let pending = pendingSubmission(in: id) {
            // A changed recipient, source or draft is a new submission.
            // Resolve the prior request without sending to the new recipient
            // or consuming this editor's draft as if it had been sent there.
            if pending.receipt == nil {
                let latest: AppState = try await session.get(["state"])
                try requireCurrentSession(session)
                apply(latest)
            }
            throw ServerError.response(status: 409, message: L10n.text("Check the earlier request before sending a different one."))
        }
        guard !hasRetiredSources(in: source), !hasRetiredSources(in: id) else {
            throw ServerError.response(status: 409, message: Self.expiredSourcesNotice)
        }
        guard input.selection?.preferredName == nil, !hasRetiredName(in: source), !hasRetiredName(in: id) else {
            throw ServerError.response(status: 409, message: NameDraftWarning.reason)
        }
        // Recheck after a retry readback. The approval never survives a
        // change of lease, route, source selection or operation target.
        if let whole {
            guard comparison == nil, shared == nil, ChatReviewBaseline(whole.choice).matches(input.selection),
                  input.operation == nil, input.targetDevice == nil, input.sensitiveReply == nil,
                  whole.permits(input.text, workspace: self, source: source, chat: id,
                                route: input.expectedRoute, attached: input.attachments != nil),
                  state.chats.first(where: { $0.id == id })?.approval?.version == input.expectedApproval
            else { throw ServerError.response(status: 409, message: ChatComparisonReview.changed) }
        }
        if let comparison {
            guard input.selection?.delivery == comparison.delivery, input.operation == nil, input.targetDevice == nil,
                  chatRoutesSeen[source] == input.expectedRoute, input.approveCloud == !input.expectedRoute.kind.isLocal,
                  input.sensitiveReply == nil,
                  comparison.permits(input.text, in: self, source: source, chat: id,
                                     route: input.expectedRoute, attached: input.attachments != nil),
                  state.chats.first(where: { $0.id == id })?.approval?.version == input.expectedApproval
            else { throw ServerError.response(status: 409, message: ChatComparisonReview.changed) }
        } else if input.selection?.delivery != nil {
            throw ServerError.response(status: 409, message: ChatComparisonReview.changed)
        }
        if let shared {
            var menu = input.selection
            menu?.sharedSubagentInput = nil
            guard comparison == nil, whole == nil, input.selection?.sharedSubagentInput?.matches(input.text) == true,
                  input.selection?.sharedSubagentInput?.continuing == shared.continuing,
                  ChatReviewBaseline(menu).matches(shared.reviewedSelection ?? turnSelections[source]),
                  input.operation == nil, input.targetDevice == nil, input.sensitiveReply == nil,
                  input.approveCloud == !input.expectedRoute.kind.isLocal,
                  shared.permits(input.text, in: self, source: source, chat: id,
                                 route: input.expectedRoute, attached: input.attachments != nil),
                  state.chats.first(where: { $0.id == id })?.approval?.version == input.expectedApproval
            else { throw ServerError.response(status: 409, message: ChatComparisonReview.changed) }
        } else if input.selection?.sharedSubagentInput != nil || (comparison == nil && input.selection?.subagents == true) {
            throw ServerError.response(status: 409, message: ChatComparisonReview.changed)
        }
        let localSolo = try await localSoloAction(session, chat: chat, source: source, input: input)
        var body = input
        body.requestID = attempt.requestID
        // A readback or options refresh above may have yielded to another window.
        if let change = try checkChange(in: id, from: source, choice: changeChoice,
                                        selection: input.selection, route: input.expectedRoute) {
            guard let selection = input.selection, input.operation == nil, input.targetDevice == nil,
                  input.attachments == nil, input.sensitiveReply == nil, input.cloudPreferenceRevision == nil
            else { throw ServerError.response(status: 409, message: WorkspaceLookup.unavailableRequest) }
            let options: ContextOptions = try await session.post(["context", "options"], body: OptionsRequest(chat))
            try requireCurrentSession(session)
            try Task.checkCancellation()
            guard currentChange(in: id)?.id == change.id, change.target.accepts(selection, in: options),
                  state.chats.first(where: { $0.id == id })?.approval?.version == input.expectedApproval else {
                throw ServerError.response(status: 409, message: WorkspaceLookup.unavailableRequest)
            }
        }
        // Options and previous receipt checks may all suspend.
        // Re-read the live snapshot immediately before handing off the body.
        try requireCurrentSession(session)
        try Task.checkCancellation()
        try checkInput(body.selection)
        guard chatRoutesSeen[source] == body.expectedRoute, body.expectedRoute.available(in: state),
              baseline.matches(turnSelections[source]), files.targets[source] == body.targetDevice,
              let current = state.chats.first(where: { $0.id == id }), current.archivedAt == nil,
              current.areaID == chat.areaID, current.projectID == chat.projectID,
              current.approval?.version == body.expectedApproval,
              current.modelID == chat.modelID, current.modelID == nil || current.modelID == body.modelID
        else { throw ChatModelProblem.changed }
        let needsReceipt = comparison != nil || whole != nil || shared != nil || changeChoice != nil
        // Persist before entering URLSession, including the in-flight window.
        // A retry may reuse only the original, still-pending request.
        try changeSubmission(id, expected: attempt.requestID == next.requestID ? nil : attempt.requestID,
                             to: attempt.requestID)
        pendingSends[id] = PendingSend(attempt: attempt, comparison: needsReceipt,
            retainedDraftDigest: comparison?.hasWithheld == true ? comparison?.originalDigest : nil,
            source: input.selection == nil ? nil : source)
        do {
            let action: ChatRoutes.Action
            if changeChoice != nil { action = .areaChange }
            else if comparison != nil { action = .comparison }
            else if shared != nil { action = .shared }
            else if let localSolo { action = localSolo }
            else if input.selection?.messageOnly == true { action = .messageOnly }
            else if input.selection?.selectedOnly == true { action = .selected }
            else { action = labels.isEmpty ? .messages : .attachments }
            let path = chatRoutes.path(action, in: id)
            let verifyReceipt: Bool
            if action == .messageOnly {
                // This endpoint already enforces the exclusive selection on
                // older hosts. It must never fall back to a regular message.
                try await update(path, body)
                verifyReceipt = needsReceipt || (submissionJournal != nil && acceptsCurrentInput)
            } else {
                let reply: AppState = try await session.post(path, body: ExplicitInput(body))
                try requireCurrentSession(session)
                // The same address may now serve a different host version.
                // Check the reply itself: apply can ignore an older revision.
                verifyReceipt = submissionJournal != nil || needsReceipt ||
                    reply.inputPolicyVersion != body.inputPolicyVersion
                apply(reply)
            }
            if verifyReceipt, pendingSubmission(in: id)?.receipt == nil {
                throw ServerError.invalidResponse
            }
            releaseSubmission(id, request: attempt.requestID)
        } catch let ServerError.response(status, message) where (400..<500).contains(status) && status != 408 {
            try requireCurrentSession(session)
            releaseSubmission(id, request: attempt.requestID)
            if status == 400, input.expectedRoute.kind.isLocal,
               message == "Review the exact turns to use, or use only this message." {
                throw ServerError.response(status: status, message: L10n.text("The host couldn’t verify the chat scope. Update the workspace host before retrying."))
            }
            if changeChoice != nil, status == 404 || status == 405 {
                throw ServerError.response(status: status, message: WorkspaceLookup.unavailableRequest)
            }
            if localSolo == .localReply, status == 404 || status == 405 {
                throw ServerError.response(status: status, message: localSoloNotice())
            }
            if shared != nil, status == 404 || status == 405 {
                throw ServerError.response(status: status, message: ChatSharedSubagentReview.unsupported)
            }
            if comparison != nil, status == 404 || status == 405 {
                throw ServerError.response(status: status, message: ChatComparisonReview.unsupported)
            }
            if input.selection?.messageOnly == true, status == 404 || status == 405 {
                throw ServerError.response(status: status, message: L10n.text("This host cannot guarantee a reply limited to this message."))
            }
            throw ServerError.response(status: status, message: message)
        } catch {
            try requireCurrentSession(session)
            // Read through the same lease. There is no automatic second POST.
            guard try await reconcile(attempt) else { throw error }
        }
    }

    // A sync update can reveal the initial message after both the POST
    // acknowledgement and the immediate readback failed. Only the exact
    // same-device receipt establishes delivery, even for identical text.
    func pendingSubmission(in chat: UUID) -> (request: UUID, receipt: Message?)? {
        guard let deviceID else { return nil }
        let request: UUID
        if let journal = submissionJournal {
            guard journal.workspace == currentWorkspaceID, journal.device == deviceID,
                  let saved = submissionIDs[chat] else { return nil }
            request = saved
        } else {
            guard let attempt = pendingSends[chat]?.attempt, attempt.workspace == currentWorkspaceID,
                  attempt.device == deviceID else { return nil }
            request = attempt.requestID
        }
        let id = ChatSubmission.messageID(device: deviceID, chat: chat, request: request)
        let receipt = state.chats.first { $0.id == chat }?.messages.last { $0.role == .user && $0.id == id }
        return (request, receipt)
    }

    /// Only live attempts retain a body fingerprint. A restored UUID can
    /// authorize a readback but cannot identify even an identical draft.
    func restoredSubmission(in chat: UUID) -> Bool {
        guard let pending = pendingSubmission(in: chat) else { return false }
        return pendingSends[chat]?.attempt.requestID != pending.request
    }

    private func readSubmission(in chat: UUID, request: UUID) async throws -> Bool {
        guard let pending = pendingSubmission(in: chat), pending.request == request else { return false }
        if pending.receipt != nil { return true }
        let session = try authenticated()
        let latest: AppState = try await session.get(["state"])
        try requireCurrentSession(session)
        apply(latest)
        guard let updated = pendingSubmission(in: chat), updated.request == request else { return false }
        return updated.receipt != nil
    }

    func recheckSubmission(in chat: UUID, request: UUID) async -> Bool {
        var confirmed = false
        await perform {
            confirmed = try await readSubmission(in: chat, request: request)
        }
        return confirmed
    }

    private func checkSubmissionStorage() throws {
        if submissionReadFailed { refreshSubmissionIDs() }
        guard !submissionReadFailed else {
            throw ServerError.response(status: 409, message: Self.submissionStorageNotice)
        }
    }

    func pendingComparison(in chat: UUID) -> Bool {
        guard let live = pendingSends[chat], live.comparison else { return false }
        return pendingSubmission(in: chat)?.request == live.attempt.requestID
    }

    func retainedComparison(in chat: UUID, request: UUID, matches original: String) -> Bool {
        guard let send = pendingSubmission(in: chat), send.request == request, send.receipt != nil,
              pendingSends[chat]?.attempt.requestID == request,
              let digest = pendingSends[chat]?.retainedDraftDigest else { return false }
        return digest == ChatComparisonReview.digest(original)
    }

    func dismissSubmission(in chat: UUID, request: UUID) -> Bool {
        guard !isWorking, let status = pendingSubmission(in: chat), status.request == request else { return false }
        let pending = pendingSends[chat]
        guard releaseSubmission(chat, request: request) else { return false }
        if status.receipt != nil, pending?.attempt.requestID == request, let source = pending?.source {
            clearSources(in: source)
        }
        return true
    }

    private func readFollowUp(_ delivery: ChatFollowUpDelivery, session: ServerClient) async throws -> Bool {
        let latest: AppState = try await session.get(["state"])
        try requireCurrentSession(session)
        guard currentWorkspaceID == delivery.target.workspaceID, session.credential?.deviceID == delivery.device else {
            throw CancellationError()
        }
        apply(latest)
        return delivery.confirmed(in: state)
    }

    func checkFollowUp(_ delivery: ChatFollowUpDelivery) async -> Bool {
        var confirmed = false
        await perform {
            let chatID = delivery.target.chatID
            let session = try authenticated()
            guard pendingFollowUps[chatID]?.id == delivery.id,
                  currentWorkspaceID == delivery.target.workspaceID, session.credential?.deviceID == delivery.device else {
                throw CancellationError()
            }
            if !delivery.confirmed(in: state) {
                guard try await readFollowUp(delivery, session: session) else {
                    throw ServerError.response(status:409, message:L10n.text("The host has not confirmed this follow-up."))
                }
            }
            guard pendingFollowUps[chatID]?.id == delivery.id else { return }
            delivery.editor?.recover(delivery)
            pendingFollowUps[chatID] = nil
            confirmed = true
        }
        return confirmed
    }

    func discardFollowUp(_ delivery: ChatFollowUpDelivery) -> Bool {
        let id = delivery.target.chatID
        guard !isWorking, pendingFollowUps[id]?.id == delivery.id else { return false }
        pendingFollowUps[id] = nil
        return true
    }

    /// These explicit host conflicts offer a different submission, never a
    /// change to the current request. Other errors keep their normal review.
    enum FollowUpAlternative: String {
        case question = "Queue the separate question or send it when this task finishes."
        case lastReply = "The last reply is in progress. Queue this message or send it after the task finishes."
    }

    /// No fallback to /messages, and no retry on a lost acknowledgement.
    /// A subsequent explicit retry reuses the same request ID after readback.
    func sendFollowUp(_ text: String, to target: ChatFollowUpTarget, mode: ChatFollowUpMode,
                      review: ChatFollowUpReview? = nil, retryID: UUID? = nil,
                      homeDraft: HomeTaskDraft? = nil,
                      offer: ((FollowUpAlternative) -> Void)? = nil) async -> Bool {
        var sent = false
        await perform {
            let session = try authenticated()
            let id = target.chatID
            let message = text.trimmed
            let changed = ServerError.response(status:409, message:L10n.text("Review the active task and send again."))
            try checkInput(nil)
            try checkSubmissionStorage()
            let seen = chatRoutesSeen[id]
            guard target.allows(mode), pendingSubmission(in: id) == nil, pendingFollowUps[id]?.id == retryID,
                  seen == nil || seen == target.route,
                  !message.isEmpty, let device = session.credential?.deviceID,
                  let chat = state.chats.first(where: { $0.id == id }),
                  !nameDrafts.contains(id), !hasRetiredSources(in: id), !hasChange(in: id), turnSelections[id] == nil, projectSelections[id] == nil, files.targets[id] == nil,
                  target.current(in: self) else { throw changed }
            guard ModelContent.classify(message) == .ordinary else {
                throw ServerError.response(status:400, message:L10n.text("Follow-ups are unavailable for this task or message."))
            }
            let reviewed = target.route.kind.isLocal ? review == nil :
                review?.retryID == retryID &&
                review?.consume(for: target, mode: mode, text: message, session: ChatSession(self)) == true
            guard reviewed else {
                throw ServerError.response(status:403, message:L10n.text("Review this message and the receiving model again."))
            }
            if target.homeTask != nil {
                guard let homeDraft, homeDraft.target == target, homeDraft.text.utf8.elementsEqual(text.utf8)
                else { throw changed }
            }
            var attempt: ChatFollowUpDelivery
            if let previous = pendingFollowUps[id] {
                guard previous.target == target, previous.device == device, previous.mode == mode,
                      previous.editor === homeDraft, homeDraft == nil || homeDraft?.pending == previous.id,
                      previous.matches(message, in: chat) else { throw changed }
                if try await readFollowUp(previous, session: session) {
                    pendingFollowUps[id] = nil
                    sent = true
                    return
                }
                guard target.current(in: self),
                      !nameDrafts.contains(id), !hasRetiredSources(in: id), !hasChange(in: id), turnSelections[id] == nil, projectSelections[id] == nil, files.targets[id] == nil,
                      pendingFollowUps[id]?.id == retryID else { throw changed }
                attempt = previous
            } else {
                attempt = try ChatFollowUpDelivery(target:target, mode:mode, text:message, device:device, chat:chat)
                attempt.editor = homeDraft
                homeDraft?.pending = attempt.id
            }
            try checkInput(nil)
            guard chatRoutesSeen[id] == seen else { throw ChatModelProblem.changed }
            let body = target.request(attempt.id, mode:mode, text:message, review:review)
            pendingFollowUps[id] = attempt
            do {
                try await update(chatRoutes.path(.followUp, in: id), ExplicitInput(body))
            } catch let ServerError.response(status, message) where (400..<500).contains(status) && status != 408 {
                pendingFollowUps[id] = nil
                if status == 409, mode == .steer, let offer, let alternative = FollowUpAlternative(rawValue: message) {
                    offer(alternative)
                    return
                }
                throw ServerError.response(status:status, message:message)
            } catch {
                try requireCurrentSession(session)
                guard try await readFollowUp(attempt, session: session) else { throw error }
            }
            guard body.accepted(in:state,device:device) else { throw ServerError.invalidResponse }
            pendingFollowUps[id] = nil
            sent = true
        }
        return sent
    }

    func withdrawFollowUp(_ item: ChatFollowUp) async {
        await perform {
            guard let request = item.withdrawal(in:state,workspace:currentWorkspaceID) else {
                throw ServerError.response(status:409, message:L10n.text("This queued message has already started."))
            }
            try await update(chatRoutes.path(.withdrawFollowUp,in:item.chatID),request)
        }
    }

    func canUseMessageOnly(in draft: UUID, attached: Bool) -> Bool {
        !attached && files.targets[draft] == nil && projectSelections[draft] == nil
    }

    func send(
        _ message: String, in chatID: UUID, modelID: UUID, approveCloud: Bool,
        attachments: [ChatFileAttachment] = [], draftID: UUID? = nil, approval: ChatSubmissionApproval? = nil
    ) async -> Bool {
        var sent = false
        await perform {
            let source = draftID ?? chatID
            try checkSubmissionStorage()
            if restoredSubmission(in: chatID), let request = submissionIDs[chatID] {
                let received = try await readSubmission(in: chatID, request: request)
                throw ServerError.response(status: 409, message: received
                    ? L10n.text("The host received your previous message. Review it before sending another.")
                    : L10n.text("Delivery is still unconfirmed. Check the chat before sending again."))
            }
            guard !hasRetiredSources(in: source), !hasRetiredSources(in: chatID) else {
                throw ServerError.response(status: 409, message: Self.expiredSourcesNotice)
            }
            guard pendingFollowUps[chatID] == nil else {
                throw ServerError.response(status:409, message:L10n.text("Check the previous follow-up before sending again."))
            }
            guard let route = chatRoutesSeen[source], route.modelID == modelID,
                  approval?.route == nil || approval?.route == route,
                  approveCloud == !route.kind.isLocal, route.available(in: state),
                  let model = state.chatModels.first(where: { $0.id == modelID }),
                  ChatSendCheck.attachments(attachments, model: model) == nil else {
                throw ChatModelProblem.changed
            }
            let staged = turnSelections[source]
            let selection = approval?.reviewedSelection ?? staged
            try checkInput(selection)
            if try checkChange(in: chatID, from: source, choice: approval?.changeChoice,
                               selection: staged, route: route) != nil {
                guard !message.trimmed.isEmpty, attachments.isEmpty, approval?.draft == nil,
                      approval?.whole == nil, approval?.shared == nil, approval?.comparison == nil else {
                    throw ServerError.response(status: 409, message: WorkspaceLookup.unavailableRequest)
                }
            } else if approval?.whole?.choice.requestsChange == true {
                throw ServerError.response(status: 409, message: WorkspaceLookup.unavailableRequest)
            }
            let comparison = approval?.comparison
            let whole = approval?.whole
            let shared = approval?.shared
            guard staged?.delivery == nil, staged?.sharedSubagentInput == nil else {
                throw ServerError.response(status: 409, message: ChatComparisonReview.changed)
            }
            if let whole {
                guard let approval, whole.matchesApproval(approval),
                      whole.permits(message, workspace: self, source: source, chat: chatID,
                                    route: route, attached: !attachments.isEmpty) else {
                    throw ServerError.response(status: 409, message: ChatComparisonReview.changed)
                }
            }
            if comparison == nil, whole == nil, shared == nil, pendingComparison(in: chatID) {
                throw ServerError.response(status: 409, message: L10n.text("Check the earlier request before sending another message."))
            }
            var sending = selection
            guard selection?.delivery == nil, selection?.sharedSubagentInput == nil else {
                throw ServerError.response(status: 409, message: ChatComparisonReview.changed)
            }
            if let comparison {
                guard let approval, comparison.matchesApproval(approval),
                      comparison.permits(message, in: self, source: source, chat: chatID,
                                         route: route, attached: !attachments.isEmpty)
                else { throw ServerError.response(status: 409, message: ChatComparisonReview.changed) }
                sending?.delivery = comparison.delivery
            } else if let shared {
                guard let approval, shared.matchesApproval(approval),
                      shared.permits(message, in: self, source: source, chat: chatID,
                                     route: route, attached: !attachments.isEmpty)
                else { throw ServerError.response(status: 409, message: ChatComparisonReview.changed) }
                // Never write this one-message authorization back to the menu.
                sending?.sharedSubagentInput = SharedSubagentInput(message, continuing: shared.continuing)
            } else if selection?.subagents == true {
                // Neither an old caller nor a retry can bypass either review.
                throw ServerError.response(status: 409, message: ChatComparisonReview.changed)
            } else if route.kind == .mlx, whole == nil, selection?.subagents == nil,
                      selection?.permitsSubagents(local: true) == true {
                // A paired host can be downgraded after its menu was loaded.
                // Preserve the user's selection and veto implicit delegation
                // on the outbound copy, even if the menu advertised opt-in.
                sending?.subagents = false
            }
            guard !hasRetiredName(in: source), !hasRetiredName(in: chatID) else {
                throw ServerError.response(status: 409, message: NameDraftWarning.reason)
            }
            if let issue = selectedMaterialIssue(selection, in: source, attached: !attachments.isEmpty) {
                throw ServerError.response(status: 400, message: issue)
            }
            if let selection, selection.messageOnly == true {
                guard !isPreview else {
                    throw ServerError.response(status: 409, message: L10n.text("This host cannot guarantee a reply limited to this message."))
                }
                guard selection.compatibleWithMessageOnly, canUseMessageOnly(in: source, attached: !attachments.isEmpty)
                else { throw ServerError.response(status: 400, message: L10n.text("Remove attachments, device targets and project checks to use just this message.")) }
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
            let seen = approval ?? ChatSubmissionApproval(
                version: state.chats.first { $0.id == chatID }?.approval?.version, draft: draftApprovals[source])
            let baseline = ChatReviewBaseline(staged)
            let consent = try SensitiveMessageReview.confirm(message, chatID: chatID, route: route,
                                                             selected: selection != nil)
            try await files.prepareMessage()
            let (operation, version) = try await prepareOperation(chatID: chatID, draftID: source, modelID: modelID,
                                                                  approveCloud: approveCloud, approval: seen)
            guard route.available(in: state), baseline.matches(turnSelections[source]) else { throw ChatModelProblem.changed }
            if selection?.excludesProjectCheck == true, operation != nil || projectSelections[source] != nil {
                throw ChatModelProblem.changed
            }
            if selection?.limitedToMessage == true, files.targets[source] != nil {
                throw ChatModelProblem.changed
            }
            try checkInput(sending)
            try await submitMessage(in: chatID, from: source,
                MessageRequest(
                    // A legacy server ignores sensitiveReply. It must see no
                    // general cloud permission, even after a native confirmation.
                    text: message, modelID: modelID, approveCloud: approveCloud && consent == nil,
                    selection: sending,
                    cloudPreferenceRevision: approveCloud && turnSelections[source]?.approvePreference == true
                        ? turnSelections[source]?.preferenceRevision : nil,
                    attachments: attachments.isEmpty ? nil : attachments, operation: operation, expectedRoute: route, targetDevice:files.targets[source],
                    expectedApproval: version, sensitiveReply: consent
                ), baseline: baseline, comparison: comparison, whole: whole, shared: shared,
                changeChoice: approval?.changeChoice
            )
            let kept = attachments.filter { $0.keepSnapshot == true }
            if !kept.isEmpty {
                let history = state.chats.first(where: { $0.id == chatID })?.messages
                let accepted = history?.last(where: { $0.role == .user && $0.attachments == attachments.map(\.label) })
                if accepted?.presentation?.blocks.map(\.id) != kept.map({ $0.id.uuidString }) {
                    // A legacy host may have accepted the message without
                    // understanding the optional flag. Do not send it again.
                    error = L10n.text("Message sent. The host did not confirm that it kept the file snapshots.")
                }
            }
            files.targets[source] = nil
            projectSelections[source] = nil
            if baseline.matches(turnSelections[source]), changeDraftIDs[source] == approval?.changeChoice {
                clearSources(in: source)
            }
            if source != chatID { chatRoutesSeen[source] = nil }
            sent = true
        }
        return sent
    }

    func archive(_ id: UUID, report: String? = nil) async -> Bool {
        guard state.aideChat?.id != id else { return false }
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
            guard let decision = details.decision(approve: approve, at: .now),
                  let session = ChatSession(self) else { return }
            await perform {
                try await update(["tasks", id.uuidString, "operations", "decision"], decision)
                guard approve, details.componentReview != nil, details.originDevice == nil, let chat = run.chatID,
                      state.tasks.contains(where: { $0.id == id && $0.isPendingReply }),
                      ChatSession(self) == session else { return }
                serviceReviews[id] = ServiceApprovalReview(task: id, operationID: decision.id,
                                                          client: try authenticated()) { [weak self] in
                    guard let self, ChatSession(self) == session else { return false }
                    return serviceReview(for: chat)?.operationID == decision.id
                }
            }
        } else if [.resume, .verify].contains(details.control(at: .now)), let sequence = details.sequence {
            await resumeWaiting(id, after: sequence)
        }
    }

    func serviceReview(for chat: UUID) -> ServiceApprovalReview? {
        guard !serviceReviews.isEmpty, ChatSession(self) != nil,
              let running = state.tasks.first(where: { $0.isReply(in: chat) && $0.status == .running }) else { return nil }
        return serviceReviews[running.id]
    }

    func startHandoff(_ id: UUID, route: ChatModelRoute, session: ChatSession) async {
        guard ChatSession(self) == session, route.available(in: state) else { return }
        await perform {
            try await update(["handoffs", id.uuidString, "start"],
                             HandoffStart(route: route, approveCloud: !route.kind.isLocal))
        }
    }

    /// A check after interrupted delivery only reads back server receipts.
    /// It never submits another operation or resumes a suspended worker.
    func refreshHandoff(session: ChatSession) async {
        guard ChatSession(self) == session else { return }
        await perform {
            let client = try authenticated()
            let current: AppState = try await client.get(["state"])
            try requireCurrentSession(client)
            apply(current)
        }
    }

    func resume(_ id: UUID, after sequence: Int? = nil) async {
        guard let task = state.tasks.first(where: { $0.id == id }), !task.needsFreshMessage,
              taskProgress?[id]?.operation == nil else { return }
        if task.hasOperations == true {
            guard let origin = task.inputMessageID, let chat = state.chats.first(where: { $0.id == task.chatID }),
                  let notice = chat.messages.first(where: { $0.id == origin })?.handoff,
                  notice.incoming, notice.status == .interrupted, notice.destination != nil else { return }
        }
        await resumeWaiting(id, after: sequence ?? taskProgress?[id]?.sequence)
    }

    private func resumeWaiting(_ id: UUID, after waiting: Int?) async {
        await perform {
            let query = waiting.map { [URLQueryItem(name: "after", value: String($0))] } ?? []
            try await update(["tasks", id.uuidString, "resume"], EmptyRequest(), query: query)
        }
    }

    func rebindReplyModel(_ id: UUID, to modelID: UUID) async {
        guard let task = state.tasks.first(where: { $0.id == id }), !task.needsFreshMessage else { return }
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

    func cancelSubagent(_ agent: SubagentProgress, displayed: TaskProgress, session: ChatSession) async {
        await perform {
            guard !isPreview, session == ChatSession(self),
                  let task = state.tasks.first(where: { $0.id == displayed.taskID }),
                  state.chats.contains(where: { $0.id == task.chatID && $0.archivedAt == nil }),
                  let body = taskProgress?[task.id]?.cancellation(of: agent, displayed: displayed,
                      task: task, workspace: currentWorkspaceID) else { return }
            let stop = PendingSubagentStop(workspaceID: displayed.workspaceID, taskID: task.id,
                                           attemptID: body.attemptID, childID: agent.id, round: body.round)
            guard subagentStops.insert(stop).inserted else { return }
            do {
                try await update(["tasks", task.id.uuidString, "subagents", agent.id.uuidString, "cancel"], body)
            } catch {
                subagentStops.remove(stop)
                throw error
            }
        }
    }

    func cancel(_ taskID: UUID) async {
        await perform { try await update(["tasks", taskID.uuidString, "cancel"], EmptyRequest()) }
    }

    @discardableResult
    func saveSettings(modelID: UUID?, preference: String?, reviewModelID: UUID?, clearReviewModel: Bool,
                      expected: SettingsBaseline? = nil) async -> Bool {
        var saved = false
        await perform {
            let input = SettingsRequest(
                defaultModelID: modelID, preference: preference,
                reviewModelID: reviewModelID, clearReviewModel: clearReviewModel,
                expected: expected ?? SettingsBaseline(state.settings)
            )
            try await submitSettings(["settings"], input)
            saved = true
        }
        return saved
    }

    func saveReplyPreference(_ preference: String, expected: SettingsBaseline? = nil) async -> Bool {
        await saveSettings(modelID: nil, preference: preference, reviewModelID: nil,
                           clearReviewModel: false, expected: expected)
    }

    func createInvite() async {
        await perform {
            let session = try authenticated()
            let result: InviteResponse = try await session.post(["pair", "invites"], body: EmptyRequest())
            try requireCurrentSession(session)
            newInvite = result.code
        }
    }

    func revokeDevice(_ id: UUID) async {
        await perform {
            let wasCurrent = id == deviceID
            let currentEndpoint = try ServerEndpoint(address)
            let session = try authenticated()
            let result: AppState = try await session.delete(["devices", id.uuidString])
            try requireCurrentSession(session)
            if wasCurrent {
                pairingRevoked()
                if let account = connection.account { try CredentialStore.discard(transitionID:account) }
                else { try CredentialStore.delete(for:currentEndpoint) }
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
private struct ChatGPTSignOut: Decodable { let state: AppState; let revoked: Bool }
private struct ChatModelSelection: Encodable {
    let modelID: UUID
    var expectedRoute: ChatModelRoute?
    var previousModelID: UUID?
}

private struct MessageRequest: Encodable {
    let inputPolicyVersion = AppState.currentInputPolicy
    var requestID: UUID? = nil
    let text: String
    let modelID: UUID
    let approveCloud: Bool
    let selection: TurnSelection?
    let cloudPreferenceRevision: Int?
    let attachments: [ChatFileAttachment]?
    let operation: ProjectIntent?
    let expectedRoute: ChatModelRoute
    let targetDevice: UUID?
    var expectedApproval: UUID?
    var sensitiveReply: SensitiveReplyConsent?
    let senderDescription = DeviceDescription.current
    let componentTimeZone = TimeZone.current.identifier
    let componentLocale = Locale.current.identifier(.bcp47)
}
private struct SettingsRequest: Encodable {
    let defaultModelID: UUID?
    let preference: String?
    let reviewModelID: UUID?
    let clearReviewModel: Bool
    let expected: SettingsBaseline
}

private struct LocalModelProfileForm: Encodable {
    let id: UUID
    let contextLength: Int?
    let useDefaultContext: Bool
}

enum LocalService {
    static func run(_ command: String, arguments: [String] = []) async throws -> String {
        #if DEBUG
        if let fixture = LocalPairingFixture.current { return try await fixture.helper(command, arguments) }
        #endif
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
                if command == "stop" || command == "start", process.terminationStatus == 75 {
                    throw ConnectionChangeError.localServiceStopping
                }
                if command == "stop" { throw ConnectionChangeError.localServiceStopFailed }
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

private struct PreviewHost: Decodable { let port: Int; let credential: AccountCredential }
