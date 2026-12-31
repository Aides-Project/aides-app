#if DEBUG
import AidesCore
import Foundation
import Synchronization
import Testing
@testable import AidesDesktop

/// The peer survives while each client starts with a new Workspace, lease and
/// journal generation. Only the private directory is shared between clients.
@MainActor struct RecoveryFixture {
    let peer: FollowWindowPeer
    let directory: URL
    let question = "Compare the dates in synthetic orchid ledger 725."
    let other = ModelProfile(name: "Local B", kind: .mlx, endpoint: "", model: "fixture-b", downloadAvailable: true)
    var chat: UUID { peer.chat.id }
    var folder: URL { directory.appending(path: "Pending Submissions") }
    var file: URL { folder.appending(path: "\(peer.cursor.workspaceID.uuidString)-\(peer.device.uuidString).json") }

    static func run(_ test: @MainActor (Self) async throws -> Void) async throws {
        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        let root = FileManager.default.temporaryDirectory.appending(path: "pending-send-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = Self(peer: peer, directory: root)
        peer.state.models.append(sample.other)
        peer.state.supportsLocalSolo = true
        peer.state.chats[0].messages = []
        peer.state.tasks = []
        let pairing = LocalPairingFixture(store: .init(directory: root), credential: nil) { _, _ in
            throw ServerError.invalidResponse
        }
        try await LocalPairingFixture.$current.withValue(pairing) { try await test(sample) }
    }

    func open(workspaceID: UUID? = nil, device: UUID? = nil, snapshot: AppState? = nil,
              transport: URLSession? = nil, token: String = "synthetic",
              _ test: @MainActor (Workspace) async throws -> Void) async throws {
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        workspace.testingSubmissionDirectory = directory
        let cursor = SyncCursor(workspaceID: workspaceID ?? peer.cursor.workspaceID, generation: UUID(), position: 0)
        let boot = SyncBootstrap(state: snapshot ?? peer.state, cursor: cursor, progress: [])
        try await workspace.withTestTransport(transport ?? peer.session) {
            let client = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:51439"),
                credential: .init(token: token, deviceID: device ?? peer.device))
            try workspace.activateLoopbackPeer(boot, using: client, local: false)
            workspace.files.stop()
            let selectedRoute: ChatModelRoute = try #require(ChatModelRoute(peer.model, in: workspace.state))
            workspace.chatRoutesSeen[chat] = selectedRoute
            try await test(workspace)
        }
    }

    func interrupt(delivered: Bool) async throws -> UUID {
        peer.loseAcknowledgement = delivered
        peer.initialRejection = delivered ? nil : 408
        peer.offlineReadback = true
        defer {
            peer.initialRejection = nil
            peer.offlineReadback = false
        }
        try await open { workspace in
            try #require(await !workspace.send(question, in: chat, modelID: peer.model.id, approveCloud: true))
            let pending = try #require(workspace.pendingSubmission(in: chat))
            #expect(!workspace.restoredSubmission(in: chat) && pending.receipt == nil)
            #expect(peer.initialSubmissions == [pending.request] && peer.readFailures == 1)
        }
        return try #require(peer.initialSubmissions.first)
    }

    func verifyOnlyIdentity(_ request: UUID) throws {
        let bytes = try Data(contentsOf: file)
        #expect(try JSONDecoder().decode([UUID: UUID].self, from: bytes) == [chat: request])
        #expect(bytes.range(of: Data(question.utf8)) == nil && bytes.range(of: Data("synthetic".utf8)) == nil)
        for (path, permissions) in [(folder, 0o700), (file, 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == permissions)
        }
    }
}

// Use the same serialized URLProtocol suite as FollowWindowPeer's other callers.
extension MessageLocationTests {
    @Test(arguments: [true, false], [true, false])
    func pendingSubmissionRecoveryChecksAWithoutSendingToB(delivered: Bool, freshBootstrap: Bool) async throws {
        try await RecoveryFixture.run { f in
            let peer = f.peer
            let before = peer.state
            let request = try await f.interrupt(delivered: delivered)
            try f.verifyOnlyIdentity(request)
            let receipt = ChatSubmission.messageID(device: peer.device, chat: f.chat, request: request)
            let expected: UUID? = delivered ? receipt : nil
            if delivered { peer.state.tasks[0].status = .completed }
            try await f.open(snapshot: freshBootstrap ? peer.state : before) { workspace in
                try #require(workspace.restoredSubmission(in: f.chat))
                #expect(workspace.pendingSubmission(in: f.chat)?.request == request)
                #expect(workspace.pendingSubmission(in: f.chat)?.receipt?.id == (freshBootstrap ? expected : nil))
                #expect(peer.initialSubmissions == [request])
                // Even identical text cannot authorize replay of a recovered ID.
                #expect(await !workspace.send(f.question, in: f.chat, modelID: peer.model.id, approveCloud: true))
                workspace.state.chats[0].modelID = f.other.id
                let selectedRoute: ChatModelRoute = try #require(ChatModelRoute(f.other, in: workspace.state))
                workspace.chatRoutesSeen[f.chat] = selectedRoute
                #expect(await !workspace.send(f.question, in: f.chat, modelID: f.other.id, approveCloud: false))
                let verified = await workspace.recheckSubmission(in: f.chat, request: request)
                #expect(verified == delivered)
                #expect(workspace.pendingSubmission(in: f.chat)?.receipt?.id == expected)
                #expect(!workspace.dismissSubmission(in: f.chat, request: UUID()))
                #expect(peer.initialSubmissions == [request] && peer.attempts.isEmpty)
            }
            try f.verifyOnlyIdentity(request)
            peer.state.chats[0].modelID = f.other.id
            try await f.open { workspace in
                try #require(workspace.dismissSubmission(in: f.chat, request: request))
                #expect(!workspace.dismissSubmission(in: f.chat, request: request))
                #expect(!FileManager.default.fileExists(atPath: f.file.path))
            }
            try await f.open { workspace in
                #expect(workspace.pendingSubmission(in: f.chat) == nil && peer.initialSubmissions == [request])
                let selectedRoute: ChatModelRoute = try #require(ChatModelRoute(f.other, in: workspace.state))
                workspace.chatRoutesSeen[f.chat] = selectedRoute
                try #require(await workspace.send("New question for B", in: f.chat, modelID: f.other.id, approveCloud: false))
                #expect(peer.initialSubmissions.count == 2 && peer.initialSubmissions.last != request)
                let body = try #require(peer.initialBodies.last)
                let payload = try AppJSON.decoder().decode(Submission.self, from: body)
                #expect(payload.modelID == f.other.id && !payload.approveCloud && payload.text == "New question for B")
                #expect(!FileManager.default.fileExists(atPath: f.file.path))
            }
        }
    }

    @Test func pendingSubmissionRecoveryRequiresExactScopeRoleAndReceipt() async throws {
        try await RecoveryFixture.run { f in
            let request = try await f.interrupt(delivered: false)
            let otherChat = Chat(title: "Unrelated room", role: .task)
            let peer = f.peer
            let receipt = ChatSubmission.messageID(device: peer.device, chat: f.chat, request: request)
            let otherReceipt = ChatSubmission.messageID(device: UUID(), chat: f.chat, request: request)
            peer.state.chats.append(otherChat)
            peer.state.chats[0].messages = [Message(f.question, role: .user, id: otherReceipt)]
            peer.state.chats[1].messages = [Message(f.question, role: .user, id: receipt)]
            for (work, viewer) in [(UUID(), peer.device), (peer.cursor.workspaceID, UUID())] {
                try await f.open(workspaceID: work, device: viewer) { workspace in
                    #expect(workspace.pendingSubmission(in: f.chat) == nil)
                    #expect(!workspace.dismissSubmission(in: f.chat, request: request))
                    #expect(await !workspace.recheckSubmission(in: f.chat, request: request))
                }
            }
            try await f.open { workspace in
                #expect(workspace.pendingSubmission(in: otherChat.id) == nil)
                #expect(!workspace.dismissSubmission(in: otherChat.id, request: request))
                peer.offlineReadback = true
                #expect(await !workspace.recheckSubmission(in: f.chat, request: request))
                #expect(peer.readFailures == 2)
                peer.offlineReadback = false
                #expect(await !workspace.recheckSubmission(in: f.chat, request: request))
                peer.state.chats[1].messages = []
                peer.state.chats[0].messages = [Message(f.question, role: .assistant, id: receipt)]
                peer.state.revision += 1
                #expect(await !workspace.recheckSubmission(in: f.chat, request: request))
                #expect(workspace.pendingSubmission(in: f.chat)?.receipt == nil)
                peer.state.chats[0].messages = [Message(f.question, role: .user, id: receipt)]
                peer.state.revision += 1
                #expect(await workspace.recheckSubmission(in: f.chat, request: request))
                #expect(workspace.pendingSubmission(in: f.chat)?.receipt?.id == receipt)
                #expect(peer.initialSubmissions == [request])
            }
        }
    }

    @Test func pendingSubmissionRecoveryWriteFailureBlocksPOSTAndDefinitiveRejectionClearsMarker() async throws {
        try await RecoveryFixture.run { f in
            let blocker = Data("fixture".utf8)
            try blocker.write(to: f.folder)
            try await f.open { workspace in
                #expect(await !workspace.send(f.question, in: f.chat, modelID: f.peer.model.id, approveCloud: true))
                #expect(f.peer.initialSubmissions.isEmpty)
            }
            try #require(try Data(contentsOf: f.folder) == blocker)
            try FileManager.default.removeItem(at: f.folder)
            f.peer.initialRejection = 403
            try await f.open { workspace in
                #expect(await !workspace.send(f.question, in: f.chat, modelID: f.peer.model.id, approveCloud: true))
                #expect(f.peer.initialSubmissions.count == 1 && workspace.pendingSubmission(in: f.chat) == nil)
            }
            try await f.open { workspace in
                #expect(!FileManager.default.fileExists(atPath: f.file.path))
                #expect(workspace.pendingSubmission(in: f.chat) == nil)
            }
        }
    }

    @Test func pendingSubmissionRecoveryStaleWindowCannotRemoveLaterRequest() async throws {
        try await RecoveryFixture.run { f in
            let earlier = try await f.interrupt(delivered: false)
            try await f.open { oldWindow in
                try #require(oldWindow.pendingSubmission(in: f.chat)?.request == earlier)
                try await f.open { secondWindow in
                    try #require(secondWindow.dismissSubmission(in: f.chat, request: earlier))
                    f.peer.initialRejection = 408
                    #expect(await !secondWindow.send("New question", in: f.chat, modelID: f.peer.model.id, approveCloud: true))
                }
                try #require(f.peer.initialSubmissions.count == 2)
                let later = try #require(f.peer.initialSubmissions.last)
                try #require(later != earlier)
                #expect(!oldWindow.dismissSubmission(in: f.chat, request: earlier))
                try f.verifyOnlyIdentity(later)
            }
            try await f.open { workspace in
                #expect(workspace.pendingSubmission(in: f.chat)?.request == f.peer.initialSubmissions.last)
            }
        }
    }

    @Test func pendingSubmissionRecoverySameVersionOKWithoutReceiptIsNotDelivery() async throws {
        try await RecoveryFixture.run { f in
            let session = PendingSendTransport.session()
            defer {
                PendingSendTransport.unconfirmed = nil
                session.invalidateAndCancel()
            }
            var response = f.peer.state
            response.revision += 1
            response.chats[0].messages.append(Message(f.question, role: .user))
            PendingSendTransport.unconfirmed = try AppJSON.encoder().encode(response)
            try await f.open(transport: session) { workspace in
                #expect(await !workspace.send(f.question, in: f.chat, modelID: f.peer.model.id, approveCloud: true))
                #expect(PendingSendTransport.posts == 1 && PendingSendTransport.checks == 1)
                let pending = try #require(workspace.pendingSubmission(in: f.chat))
                #expect(pending.receipt == nil)
                try f.verifyOnlyIdentity(pending.request)
            }
            try await f.open(snapshot: response) { workspace in
                #expect(workspace.restoredSubmission(in: f.chat))
                #expect(workspace.pendingSubmission(in: f.chat)?.receipt == nil)
                #expect(f.peer.initialSubmissions.isEmpty)
            }
        }
    }

    @Test func pendingSubmissionRecoveryInFlightExitThenRevokedLease() async throws {
        try await RecoveryFixture.run { f in
            let session = PendingSendTransport.session()
            defer { session.invalidateAndCancel() }
            var held: UUID?
            try await f.open(transport: session) { workspace in
                let sending = Task { @MainActor in
                    await workspace.send(f.question, in: f.chat, modelID: f.peer.model.id, approveCloud: true)
                }
                defer { sending.cancel() }
                let deadline = ContinuousClock.now + .seconds(4)
                while PendingSendTransport.posts == 0 && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(PendingSendTransport.posts == 1 && workspace.isWorking)
                let request = try #require(workspace.pendingSubmission(in: f.chat)?.request)
                held = request
                try f.verifyOnlyIdentity(request)
                #expect(!workspace.dismissSubmission(in: f.chat, request: request))
                workspace.stopTestPeer()
                let reportedSent = await sending.value
                #expect(!reportedSent)
                #expect(workspace.pendingSubmission(in: f.chat) == nil)
            }
            let request = try #require(held)
            try f.verifyOnlyIdentity(request)
            try await f.open(transport: session, token: "replacement-lease") { workspace in
                try #require(workspace.pendingSubmission(in: f.chat)?.request == request)
                #expect(await !workspace.recheckSubmission(in: f.chat, request: request))
                #expect(PendingSendTransport.revocations == 1)
                #expect(!workspace.isConnected && workspace.pendingSubmission(in: f.chat) == nil)
                #expect(!workspace.dismissSubmission(in: f.chat, request: request))
            }
            try f.verifyOnlyIdentity(request)
            try await f.open { workspace in
                #expect(workspace.restoredSubmission(in: f.chat))
                #expect(workspace.pendingSubmission(in: f.chat)?.request == request)
                #expect(PendingSendTransport.posts == 1 && f.peer.initialSubmissions.isEmpty)
            }
        }
    }
}

/// The shared peer commits a matching receipt on success. Here a 200 can
/// lack that receipt, or the upload can remain in flight through teardown.
private final class PendingSendTransport: URLProtocol, @unchecked Sendable {
    private struct State {
        var posts = 0
        var revocations = 0
        var checks = 0
        var unconfirmed: Data?
    }
    private static let state = Mutex(State())
    static var posts: Int { state.withLock { $0.posts } }
    static var revocations: Int { state.withLock { $0.revocations } }
    static var checks: Int { state.withLock { $0.checks } }
    static var unconfirmed: Data? {
        get { state.withLock { $0.unconfirmed } }
        set { state.withLock { $0.unconfirmed = newValue } }
    }

    @MainActor static func session() -> URLSession {
        state.withLock { $0 = State() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PendingSendTransport.self]
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "127.0.0.1", url.port == 51439 else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidAddress)
            return
        }
        let auth = request.value(forHTTPHeaderField: "Authorization")
        switch (request.httpMethod, url.lastPathComponent) {
        case ("POST", "messages") where auth == "Bearer synthetic":
            Self.state.withLock { $0.posts += 1 }
            if let data = Self.unconfirmed { respond(url, 200, data) }
        case ("GET", "changes"), ("GET", "reply-preview"):
            break
        case ("GET", "state") where auth == "Bearer replacement-lease":
            Self.state.withLock { $0.revocations += 1 }
            respond(url, 401, Data(#"{"reason":"Fixture revoked"}"#.utf8))
        case ("GET", "state") where auth == "Bearer synthetic":
            Self.state.withLock { $0.checks += 1 }
            if let data = Self.unconfirmed { respond(url, 200, data) }
            else { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) }
        default:
            client?.urlProtocol(self, didFailWithError: ServerError.invalidAddress)
        }
    }

    private func respond(_ url: URL, _ status: Int, _ data: Data) {
        let headers = [ChatPresentationProtocol.header: ChatPresentationProtocol.version,
                       ChatPresentationProtocol.turnHeader: ChatPresentationProtocol.turnVersion]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
