#if DEBUG
import AidesCore
import Foundation
import Testing
import UserNotifications
@testable import AidesDesktop

/// A URLProtocol scoped to a test URLSession. Keep the changes poll pending
/// until the test has a real in-flight Apple callback on the retiring lease.
private final class LeaseTransport: URLProtocol, @unchecked Sendable {
    @MainActor static var peers = [UUID: LeaseServer]()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    // Foundation creates the protocol on its queue. Hand it off exactly
    // once. Only the main actor handles the request and replies thereafter.
    private struct Delivery: Sendable {
        let transport: LeaseTransport
        @MainActor func run() { transport.deliver() }
    }

    override func startLoading() {
        let delivery = Delivery(transport: self)
        Task { @MainActor in delivery.run() }
    }

    @MainActor private func deliver() {
        do {
            guard let host = request.url?.host, host.hasSuffix(".example.invalid"),
                  let id = UUID(uuidString: String(host.prefix(36))), let peer = Self.peers[id],
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic" else {
                throw ServerError.invalidAddress
            }
            try peer.receive(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    func respond(_ value: some Encodable, status: Int = 200) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let format = ISO8601DateFormatter()
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var box = encoder.singleValueContainer()
            try box.encode(format.string(from: date))
        }
        let data = try encoder.encode(value)
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) else {
            throw ServerError.invalidResponse
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    func body() throws -> Data {
        if let bytes = request.httpBody { return bytes }
        guard let stream = request.httpBodyStream else { throw ServerError.invalidResponse }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while bytes.count <= 65536 {
            let count = stream.read(&chunk, maxLength: 4096)
            if count == 0 { return bytes }
            guard count > 0 else { throw ServerError.invalidResponse }
            bytes.append(contentsOf: chunk.prefix(count))
        }
        throw ServerError.invalidResponse
    }
}

@MainActor
private final class LeaseServer {
    let device = UUID()
    let workspace: UUID
    let generation: UUID
    private let ticket = UUID()
    private let lease = UUID()
    private let expiry = Date.now.addingTimeInterval(45)
    private var claimed = Set<UUID>()
    var sessions = [UUID]()
    var completed = [UUID]()
    var adapters = [AppleAdapterProbe]()
    var delayed: CheckedContinuation<Void, Never>?
    var changes: LeaseTransport?
    var previewCount = 0
    var artworkIndex: ComponentJSON?
    var home: HomeAgentSnapshot?
    var homeReads = 0
    var homeNotices = [HomeAgentAction.Action]()
    var grantsHomeNotice = true
    var onHomeClaim: (() -> Void)?
    var bootstrapReads = 0
    private var pending: SyncBootstrap?

    init(workspace: UUID = UUID(), generation: UUID = UUID()) {
        self.workspace = workspace
        self.generation = generation
    }

    func advance(to revision: Int, invalidate: Bool = false) throws {
        let poll = try #require(changes)
        let url = try #require(poll.request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        #expect(query?.first { $0.name == "after" }?.value == baseline(revision - 1).cursor.token)
        let next = baseline(revision)
        let commit = SyncCommit(position: next.cursor.position, previousRevision: revision - 1, revision: revision,
                                events: [], patches: [], invalidate: invalidate)
        if invalidate { pending = next }
        changes = nil
        try poll.respond(SyncPage(cursor: next.cursor, revision: revision, hasMore: false, reset: false, commits: [commit]))
    }

    func baseline(_ revision: Int, generation: UUID? = nil, workspace: UUID? = nil) -> SyncBootstrap {
        var state = AppState()
        state.inputPolicyVersion = AppState.currentInputPolicy
        state.revision = revision
        let cursor = SyncCursor(workspaceID: workspace ?? self.workspace, generation: generation ?? self.generation,
                                position: Int64(revision))
        return SyncBootstrap(state: state, cursor: cursor, progress: [], homeAgentVersion: home == nil ? nil : 1)
    }

    func reset(to next: SyncBootstrap) throws {
        let poll = try #require(changes)
        changes = nil
        pending = next
        try poll.respond(SyncPage(cursor: next.cursor, revision: next.state.revision,
                                  hasMore: false, reset: true, commits: []))
    }

    func receive(_ connection: LeaseTransport) throws {
        switch connection.request.url?.path {
        case "/api/v1/sync/changes":
            #expect(changes == nil, "Only one changes poll should be live")
            changes = connection
        case "/api/v1/sync/bootstrap":
            #expect(connection.request.httpMethod == "GET")
            bootstrapReads += 1
            try connection.respond(try #require(pending))
            pending = nil
        case "/api/v1/home":
            #expect(connection.request.httpMethod == "GET")
            homeReads += 1
            try connection.respond(try #require(home))
        case "/api/v1/home/claim":
            let action = try AppJSON.decoder().decode(HomeAgentAction.self, from: connection.body())
            try #require(action.action == .claim)
            try homeNotice(action, connection)
        case "/api/v1/home/action":
            #expect(connection.request.httpMethod == "POST")
            let data = try connection.body()
            let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            try #require(fields["explicitInput"] == nil)
            let action = try AppJSON.decoder().decode(HomeAgentAction.self, from: data)
            try #require(action.workspaceID == workspace && action.question == nil)
            if action.action == .delivered || action.action == .failed {
                try homeNotice(action, connection)
                return
            }
            let current = try #require(home)
            var response = HomeAgentSnapshot(workspaceID: workspace, revision: current.revision + 1)
            response.items = current.items
            response.conversations = current.conversations
            switch action.action {
            case .open:
                let item = try #require(current.items.first)
                try #require(action.itemID == item.id && action.version == item.version && !item.isRead)
                response.items[0].isRead = true
            case .archive:
                let index = try #require(current.conversations.firstIndex { $0.id == action.conversationID })
                response.conversations[index].archived = true
            default:
                Issue.record("Unexpected Home action on the paired lease")
                throw ServerError.invalidResponse
            }
            home = response
            try connection.respond(response)
        case "/api/v1/components/manage":
            let payload = try JSONDecoder().decode(ComponentJSON.self, from: connection.body())
            try #require(payload.text("action") == "center" && payload.text("kind") == "index")
            try #require(payload.text("workspaceID") == workspace.uuidString)
            try connection.respond(try #require(artworkIndex))
        case "/api/v1/reply-preview":
            previewCount += 1
            try connection.respond(["reason": "unsupported"], status: 404)
        case "/api/v1/apple-bridge":
            let call = try JSONDecoder().decode(AppleBridgeCall.self, from: connection.body())
            #expect(call.workspace == workspace)
            try connection.respond(reply(call))
        default:
            Issue.record("Unexpected route in isolated desktop session")
            throw ServerError.invalidAddress
        }
    }

    private func homeNotice(_ action: HomeAgentAction, _ connection: LeaseTransport) throws {
        let current = try #require(home)
        var item = try #require(current.items.first)
        try #require(connection.request.httpMethod == "POST" && action.workspaceID == workspace)
        try #require(action.itemID == item.id && action.version == item.version && !item.isRead)
        if action.action == .claim {
            try #require(item.eligible && homeNotices.isEmpty)
            item.eligible = false
            item.notificationClaimedHere = grantsHomeNotice
            onHomeClaim?()
        } else {
            try #require(homeNotices == [.claim] && item.notificationClaimedHere)
            item.notificationClaimedHere = action.action == .delivered
        }
        homeNotices.append(action.action)
        var next = HomeAgentSnapshot(workspaceID: workspace, revision: current.revision + 1)
        next.settings = current.settings
        next.items = [item]
        home = next
        if action.action == .claim { try connection.respond(HomeAgentClaim(granted: grantsHomeNotice)) }
        else { try connection.respond(next) }
    }

    private func reply(_ call: AppleBridgeCall) -> AppleBridgeReply {
        switch call.action {
        case .register:
            sessions.append(call.session)
        case .poll:
            return .init(ticket: claimed.contains(call.session) ? nil : ticket)
        case .claim:
            claimed.insert(call.session)
            let invocation = AppleInvocation(workspace: workspace, origin: UUID(), host: nil,
                approver: nil, target: device, area: UUID(), project: nil, component: "test",
                installation: UUID(), binding: UUID(), generation: UUID(), resource: "opaque",
                profile: "apple.calendar", operation: "get", input: .object([:]), mutation: false)
            return .init(ticket: ticket, lease: lease, invocation: invocation, expires: expiry)
        case .check:
            #expect(call.ticket == ticket && call.lease == lease)
            return .init(ticket: ticket, lease: lease, expires: expiry)
        case .complete:
            #expect(call.result?.value == .object(["available": .bool(true)]))
            completed.append(call.session)
        case .disconnect: break
        }
        return .init()
    }

    func registry() -> AppleServiceRegistry {
        let adapter = AppleAdapterProbe()
        let hold = adapters.isEmpty
        adapter.behavior = { [weak self] _ in
            if hold, let self { await withCheckedContinuation { self.delayed = $0 } }
            return .object(["available": .bool(true)])
        }
        adapters.append(adapter)
        return AppleServiceRegistry([adapter], session: { .interactive }, permits: { _, _ in true })
    }
}

/// Stand in only for the OS and its clock. The request itself comes from
/// the production adapter and remains pending until explicitly confirmed.
@MainActor
private final class LeaseNotificationCenter {
    var now = Date(timeIntervalSince1970: 2_000_000_000)
    var authorization = UNAuthorizationStatus.authorized
    var alerts = UNNotificationSetting.enabled
    var prompts = 0
    var fail = false
    var requests = [UNNotificationRequest]()
    var deliveries = Set(["record.keep", "home-agent.obsolete"])
    var pending = Set(["record.keep", "home-agent.obsolete"])
    var checks = 0

    var adapter: HomeAgentNotices.Center {
        .init(settings: { (self.authorization, self.alerts) },
              authorize: { _ in self.prompts += 1 },
              delivered: { self.checks += 1; return self.deliveries },
              removePending: { self.pending.subtract($0) },
              removeDelivered: { self.deliveries.subtract($0) },
              add: { request in
                  self.requests.append(request)
                  if self.fail { throw ServerError.invalidResponse }
                  self.pending.insert(request.identifier)
              }, device: .init(application: NotificationCenter(), workspace: NotificationCenter(),
                               interactive: { true }, now: { self.now }))
    }
}

@MainActor
struct WorkspaceDeviceLeaseTests {
    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "Timed out waiting for the workspace or Apple bridge")
    }

    private func bindArtwork(_ media: CenterMedia, client: ComponentClient, peer: LeaseServer) async throws -> ImageReference {
        let digest = String(repeating: "c", count: 64)
        let icon = ComponentJSON.object([
            "path": .string("/component-center/v1/assets/" + digest + ".png"), "sha256": .string(digest),
            "bytes": .number(128), "width": .number(72), "height": .number(72), "scale": .number(1)
        ])
        let entry = ComponentJSON.object([
            "id": .string("calendar"), "repository": .string("Aides-Project/comp-calendar"),
            "version": .string("1.0.0"), "minAidesVersion": .string("0.8.0"),
            "ownerID": .number(368857922), "repositoryID": .number(111),
            "digest": .string(String(repeating: "a", count: 64)), "commit": .string(String(repeating: "b", count: 40))
        ])
        let catalog = ComponentJSON.object([
            "workspaceID": .string(peer.workspace.uuidString), "deviceID": .string(peer.device.uuidString),
            "centerVersion": .number(1), "catalogRevision": .number(1), "entries": .array([entry]),
            "expiresAt": .string(Date.now.addingTimeInterval(300).ISO8601Format())
        ])
        let record = entry.updating("assets", .object(["color": .array([icon])]))
        peer.artworkIndex = .object([
            "workspaceID": .string(peer.workspace.uuidString), "catalogRevision": .number(1),
            "cached": .bool(false), "checkedAt": .string(Date.now.ISO8601Format()),
            "content": .object(["schemaVersion": .number(1), "locale": .string("en"), "entries": .array([record])])
        ])
        await media.bind(client: client, catalog: catalog, locale: "en", preloadDiscovery: false)
        await media.refresh()
        return try #require(media.listingIcons(scale: 1).first)
    }

    private func savedConversation(for item: HomeAgentItem) -> HomeAgentConversation {
        var conversation = HomeAgentConversation()
        conversation.itemID = item.id
        conversation.itemVersion = item.version
        conversation.turns = [.init(question: "Why now?", answer: "Synthetic local answer")]
        return conversation
    }

    @Test func homeAgentUsesThePairedLeaseBeforeAnyViewOpensAndDropsRevokedSources() async throws {
        let peer = LeaseServer()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LeaseTransport.self]
        let transport = URLSession(configuration: config)
        LeaseTransport.peers[peer.device] = peer
        let workspace = Workspace()
        workspace.testingAppleRegistry = peer.registry
        defer {
            workspace.stopTestPeer()
            peer.delayed?.resume()
            LeaseTransport.peers[peer.device] = nil
            transport.invalidateAndCancel()
        }
        let item = HomeAgentItem(id: "source", version: "v1", kind: .waiting)
        let conversation = savedConversation(for: item)
        peer.home = HomeAgentSnapshot(workspaceID: peer.workspace, revision: 5)
        peer.home?.items = [item]
        peer.home?.conversations = [conversation]
        try await ServerClient.$testSession.withValue(transport) {
            try workspace.activateTestPeer(peer.baseline(5), device: peer.device)
            try await waitFor { workspace.home.snapshot?.items == [item] && peer.changes != nil && peer.delayed != nil }
            #expect(peer.homeReads == 1 && workspace.home.supported)
            var ask = HomeAgentAction(workspaceID: peer.workspace, action: .ask, item: item)
            ask.conversationID = UUID()
            ask.question = "Why now?"
            ask.language = "en"
            // The retired Inbox cannot submit a free-form question. Opening
            // the source still uses this lease and preserves its saved history.
            await #expect(throws: CancellationError.self) { try await workspace.home.perform(ask) }
            let result = try await workspace.home.perform(.init(workspaceID: peer.workspace, action: .open, item: item))
            #expect(result.revision == 6 && result.items.first?.isRead == true)
            #expect(result.conversations == [conversation])
            #expect(workspace.state.chats.isEmpty && workspace.state.tasks.isEmpty)
            #expect(workspace.state.revision == 5)
            // An unrelated active window receives the next baseline while
            // Home itself remains closed. No old conversation should survive.
            peer.home = HomeAgentSnapshot(workspaceID: peer.workspace, revision: 7)
            // Even a stale history row must disappear when its source is revoked.
            peer.home?.conversations = [conversation]
            try peer.reset(to: peer.baseline(7))
            try await waitFor { workspace.home.snapshot?.revision == 7 && peer.changes != nil }
            #expect(workspace.home.snapshot?.items.isEmpty == true)
            #expect(workspace.home.snapshot?.conversations.isEmpty == true)
            #expect(peer.homeReads == 2)
            let poll = try #require(peer.changes)
            try poll.respond(["reason": "revoked"], status: 401)
            try await waitFor { !workspace.isConnected }
            #expect(workspace.home.snapshot == nil && !workspace.home.supported)
        }
    }

    enum HomeDelivery: CaseIterable { case denied, alertsOff, otherDevice, revokedDuringClaim, failed, confirmed }

    @Test(arguments: HomeDelivery.allCases)
    func pairedHomeNotificationChecksPermissionAndConfirmsOnlyTheDeliveredVersion(_ flow: HomeDelivery) async throws {
        let name = "home-notice-\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: name))
        defer { preferences.removePersistentDomain(forName: name) }
        let language = DesktopLocalization(preferences: preferences)
        if flow == .denied { language.language = .simplifiedChinese }
        let expected = language.language.rawValue
        if flow != .denied { #expect(preferences.object(forKey: "aides.language") == nil) }
        try await DesktopLocalization.$shared.withValue(language) { try await checkHomeDelivery(flow) }
        #expect(preferences.string(forKey: "aides.language") == expected)
    }

    private func checkHomeDelivery(_ flow: HomeDelivery) async throws {
        let peer = LeaseServer(), center = LeaseNotificationCenter()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LeaseTransport.self]
        let transport = URLSession(configuration: config)
        LeaseTransport.peers[peer.device] = peer
        let workspace = Workspace()
        workspace.testingAppleRegistry = peer.registry
        workspace.testingHomeCenter = center.adapter
        defer {
            workspace.stopTestPeer()
            peer.delayed?.resume()
            LeaseTransport.peers[peer.device] = nil
            transport.invalidateAndCancel()
        }
        let expected: [HomeAgentAction.Action]
        switch flow {
        case .denied: center.authorization = .denied; expected = []
        case .alertsOff: center.alerts = .disabled; expected = []
        case .otherDevice: peer.grantsHomeNotice = false; expected = [.claim]
        case .revokedDuringClaim:
            peer.onHomeClaim = { center.authorization = .denied }
            expected = [.claim, .failed]
        case .failed: center.fail = true; expected = [.claim, .failed]
        case .confirmed: expected = [.claim, .delivered]
        }
        var item = HomeAgentItem(id: "private-source", version: "private-version", kind: .meeting)
        item.sourceNames = ["Private presentation"]
        item.expiresAt = center.now.addingTimeInterval(900)
        item.eventDate = center.now.addingTimeInterval(1200)
        item.eligible = true
        peer.home = HomeAgentSnapshot(workspaceID: peer.workspace, revision: 5)
        peer.home?.settings.notifications = true
        peer.home?.items = [item]

        try await ServerClient.$testSession.withValue(transport) {
            try workspace.activateTestPeer(peer.baseline(5), device: peer.device)
            try await waitFor {
                peer.changes != nil && peer.delayed != nil && workspace.home.notificationPermission != nil &&
                !center.deliveries.contains("home-agent.obsolete")
            }
            if flow == .confirmed {
                try await waitFor { center.requests.count == 1 && center.checks >= 2 }
                let request = try #require(center.requests.first)
                #expect(request.identifier == HomeAgentNotices.identifier(workspaceID: peer.workspace,
                                                                        deviceID: peer.device, item: item))
                #expect(request.trigger == nil && request.content.sound == nil && request.content.badge == nil)
                #expect(request.content.userInfo.isEmpty && request.content.categoryIdentifier.isEmpty)
                #expect(request.content.title == "Aides")
                #expect(request.content.body == L10n.text("There’s a time-sensitive item to review in Home."))
                #expect(peer.homeNotices == [.claim] && center.pending.contains(request.identifier))
                // Confirm via the next subscription heartbeat, never a manual
                // call to the client's refresh or receipt functions.
                center.pending.remove(request.identifier)
                center.deliveries.insert(request.identifier)
                center.now.addTimeInterval(61)
                try peer.advance(to: 6)
            }
            let revision = 5 + expected.count
            try await waitFor {
                workspace.home.snapshot?.revision == revision && peer.homeNotices == expected && peer.changes != nil
            }
            #expect(workspace.home.snapshot?.items.first?.isRead == false)
            let reads = expected.isEmpty ? 1 : 2
            #expect(peer.homeReads == reads)
            if flow == .denied || flow == .alertsOff || flow == .revokedDuringClaim {
                #expect(workspace.home.notificationPermission == "denied")
            }
            let submissions = flow == .confirmed || flow == .failed ? 1 : 0
            #expect(center.requests.count == submissions && center.prompts == 0)
            if flow == .confirmed {
                let request = try #require(center.requests.first)
                #expect(center.deliveries.contains(request.identifier))
            }
            // Catch the subscription up to the claim and receipt, then have
            // another device retire the source through ordinary sync.
            while workspace.state.revision < revision {
                let next = workspace.state.revision + 1
                try peer.advance(to: next)
                try await waitFor { workspace.state.revision == next && peer.changes != nil }
            }
            peer.home = HomeAgentSnapshot(workspaceID: peer.workspace, revision: revision + 1)
            peer.home?.settings.notifications = true
            try peer.advance(to: revision + 1)
            try await waitFor {
                workspace.state.revision == revision + 1 && workspace.home.snapshot == peer.home &&
                    !workspace.home.isRechecking && center.deliveries == ["record.keep"]
            }
            #expect(center.pending == ["record.keep"] && center.requests.count == submissions)
            #expect(peer.homeNotices == expected && peer.homeReads == reads + 1 && peer.bootstrapReads == 0)
        }
    }

    @Test func homeChangesReachBothLiveSubscriptionsWithoutWorkspaceBootstrapGETs() async throws {
        let id = UUID(), generation = UUID()
        let peers = (0..<2).map { _ in LeaseServer(workspace: id, generation: generation) }
        let clients = peers.map { _ in Workspace() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LeaseTransport.self]
        let session = URLSession(configuration: config)
        defer {
            for (workspace, peer) in zip(clients, peers) {
                workspace.stopTestPeer()
                peer.delayed?.resume()
                LeaseTransport.peers[peer.device] = nil
            }
            session.invalidateAndCancel()
        }
        func ready(_ revision: Int) -> Bool {
            zip(clients, peers).allSatisfy { workspace, peer in
                workspace.state.revision == revision && workspace.home.snapshot?.revision == revision &&
                    peer.changes != nil && peer.delayed != nil
            }
        }
        try await ServerClient.$testSession.withValue(session) {
            var item = HomeAgentItem(id: "source", version: "v1", kind: .waiting)
            var conversation = savedConversation(for: item)
            for (workspace, peer) in zip(clients, peers) {
                peer.home = HomeAgentSnapshot(workspaceID: id, revision: 5)
                peer.home?.items = [item]
                if peer === peers[0] { peer.home?.conversations = [conversation] }
                LeaseTransport.peers[peer.device] = peer
                workspace.testingAppleRegistry = peer.registry
                try workspace.activateTestPeer(peer.baseline(5), device: peer.device)
            }
            try await waitFor { ready(5) }
            #expect(clients[0].home.snapshot?.conversations == [conversation])
            #expect(clients[1].home.snapshot?.conversations.isEmpty == true)
            var archive = HomeAgentAction(workspaceID: id, action: .archive)
            archive.conversationID = conversation.id
            _ = try await clients[0].home.perform(archive)
            conversation.archived = true
            peers[1].home = HomeAgentSnapshot(workspaceID: id, revision: 6)
            peers[1].home?.items = [item]
            for peer in peers { try peer.advance(to: 6) }
            try await waitFor { ready(6) }
            #expect(peers.map(\.homeReads) == [1, 2])
            #expect(clients[0].home.snapshot?.conversations == [conversation])
            #expect(clients[1].home.snapshot?.conversations.isEmpty == true)

            item.isRead = true
            for peer in peers {
                let previous = try #require(peer.home)
                peer.home = HomeAgentSnapshot(workspaceID: id, revision: 7)
                peer.home?.conversations = previous.conversations
                peer.home?.items = [item]
                try peer.advance(to: 7)
            }
            try await waitFor { ready(7) }
            #expect(peers.map(\.homeReads) == [2, 3])
            #expect(peers.map(\.bootstrapReads) == [0, 0])
            #expect(clients.allSatisfy { $0.home.snapshot?.items.first?.isRead == true })
            #expect(clients[0].home.snapshot?.conversations == [conversation])
            #expect(clients[1].home.snapshot?.conversations.isEmpty == true)

            // A real business invalidation must still reconnect both clients.
            for peer in peers {
                peer.home = HomeAgentSnapshot(workspaceID: id, revision: 8)
                try peer.advance(to: 8, invalidate: true)
            }
            try await waitFor { ready(8) }
            #expect(peers.map(\.bootstrapReads) == [1, 1])
            #expect(clients.allSatisfy { $0.home.snapshot?.items.isEmpty == true })
        }
    }

    enum Change: CaseIterable { case rollback, rebuilt, differentWorkspace }

    @Test(arguments: Change.allCases)
    func replacesServicesOnlyForANewLease(_ change: Change) async throws {
        let peer = LeaseServer()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LeaseTransport.self]
        let transport = URLSession(configuration: config)
        LeaseTransport.peers[peer.device] = peer
        let workspace = Workspace()
        workspace.testingAppleRegistry = peer.registry
        defer {
            workspace.files.stop()
            peer.delayed?.resume()
            LeaseTransport.peers[peer.device] = nil
            transport.invalidateAndCancel()
        }
        try await ServerClient.$testSession.withValue(transport) {
            try workspace.activateTestPeer(peer.baseline(5), device: peer.device)
            let original = try workspace.authenticated()
            try await waitFor { peer.changes != nil && peer.delayed != nil && peer.previewCount == 1 }
            let oldCallback = try #require(peer.adapters.first?.calls.first)
            let host = try #require(ComponentUpdateHost.current(workspace))
            let client = ComponentClient(workspace: workspace, area: nil)
            let media = CenterMedia(pipeline: ImagePipeline(store: ImageStore(directory: nil)), useSeed: false)
            defer { media.reset() }
            let icon = try await bindArtwork(media, client: client, peer: peer)
            try peer.reset(to: peer.baseline(6))
            try await waitFor { workspace.state.revision == 6 && peer.changes != nil }
            #expect(try original.belongsToSameLease(as: workspace.authenticated()))
            #expect(peer.sessions.count == 1 && peer.adapters.count == 1)
            #expect(workspace.connectionRevision == 1)
            #expect(client.mediaHost?() == host)
            #expect(media.permits(icon))

            switch change {
            case .rollback: try peer.reset(to: peer.baseline(1))
            case .rebuilt: try peer.reset(to: peer.baseline(6, generation: UUID()))
            case .differentWorkspace: try peer.reset(to: peer.baseline(7, workspace: UUID()))
            }
            try await waitFor { workspace.connectionRevision == 2 }
            #expect(client.mediaHost?() != host)
            #expect(!media.permits(icon))
            #expect(media.index == nil && media.listingIcons(scale: 1).isEmpty)
            #expect(peer.adapters.first?.closed == true)
            peer.delayed?.resume()
            peer.delayed = nil
            await #expect(throws: AppleFailure.revoked) { try await oldCallback.check() }
            if change == .differentWorkspace {
                #expect(!workspace.isConnected && workspace.deviceID == nil)
                #expect(peer.adapters.count == 1 && peer.completed.isEmpty)
                #expect(workspace.workspaceResetRevision == 1)
                return
            }

            let next = try #require(ComponentUpdateHost.current(workspace))
            #expect(next != host && client.mediaHost?() == next)
            #expect(next.workspace == host.workspace && next.device == host.device)
            #expect(next.reset == host.reset && next.address == host.address)
            let newIcon = try await bindArtwork(media, client: client, peer: peer)
            #expect(newIcon.cacheKey == icon.cacheKey && newIcon.scope != icon.scope)
            #expect(media.permits(newIcon) && !media.permits(icon))
            let replacement = try workspace.authenticated()
            #expect(original.endpoint.url == replacement.endpoint.url)
            #expect(original.credential?.deviceID == replacement.credential?.deviceID)
            #expect(!original.belongsToSameLease(as: replacement))
            #expect(workspace.workspaceResetRevision == 0)
            #expect(workspace.state.revision == (change == .rollback ? 1 : 6))
            try await waitFor { peer.completed.count == 1 && peer.changes != nil && peer.previewCount == 2 }
            #expect(peer.adapters.count == 2 && peer.adapters.last?.calls.count == 1)
            #expect(peer.sessions.count == 2 && Set(peer.sessions).count == 2)
            #expect(peer.completed.first == peer.sessions.last)

            let poll = try #require(peer.changes)
            try poll.respond(["reason": "revoked"], status: 401)
            try await waitFor { !workspace.isConnected }
            #expect(workspace.connectionRevision == 3 && workspace.currentWorkspaceID == nil)
            #expect(peer.adapters.allSatisfy { $0.closed })
            let revokedCallback = try #require(peer.adapters.last?.calls.first)
            await #expect(throws: AppleFailure.revoked) { try await revokedCallback.check() }
            #expect(peer.completed.count == 1)
        }
    }
}
#endif
