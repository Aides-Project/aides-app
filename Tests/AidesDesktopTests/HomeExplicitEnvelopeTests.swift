#if DEBUG
import AidesCore
import Foundation
import Synchronization
import Testing
@testable import AidesDesktop

/// Intercept only this suite's ephemeral session, including structured
/// task queries. Record what URLSession actually sends, without headers.
private final class HomeEnvelopeTransport: URLProtocol, @unchecked Sendable {
    struct Exchange: Sendable {
        let status: Int
        let response: Data
        var posts: [(path: String, body: Data)] = []
        var acceptedPolicy: Int?
        var declined = 0
    }

    static let exchange = Mutex(Exchange(status: 500, response: Data()))

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard request.httpMethod == "POST", let url = request.url, url.host == "127.0.0.1",
              url.query == nil, let body = requestBody() else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        let (status, data) = Self.exchange.withLock { state in
            state.posts.append((url.path, body))
            // Both versions understand the envelope. The simulated v1 peer
            // must check the proposal even when nested in a confirmation.
            if let version = state.acceptedPolicy {
                guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let input = root["explicitInput"] as? [String: Any] else { return (400, Data()) }
                let proposal = input["proposal"] as? [String: Any] ?? input
                guard let sent = proposal["inputPolicyVersion"] as? Int else { return (400, Data()) }
                if sent != version {
                    state.declined += 1
                    return (409, Data())
                }
            }
            return (state.status, state.response)
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count < 64 * 1024 {
            let count = stream.read(&buffer, maxLength: 1024)
            if count == 0 { return data }
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
        }
        return nil
    }
}

@MainActor
@Suite(.serialized)
struct HomeExplicitEnvelopeTests {
    private let workspace = UUID()
    private let device = UUID()

    private func withServer(attaching desktop: Workspace? = nil,
                            _ run: @MainActor (HomeAgentAPI) async throws -> Void) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HomeEnvelopeTransport.self]
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        try await ServerClient.$testSession.withValue(session) {
            let client = try ServerClient(endpoint: ServerEndpoint("http://127.0.0.1:53127"),
                                          credential: .init(token: "synthetic", deviceID: device))
            if let desktop {
                var lease = client
                lease.requests = ConnectionRequests(revoked: {})
                desktop.previewPeer(lease, cursor: .init(workspaceID: workspace, generation: UUID(), position: 0))
            }
            try await run(.server(client))
        }
    }

    /// Compare the entire JSON tree with the original DTO. An extra root
    /// key, nested wrapper or changed field must all fail the comparison.
    private func check<Input: Codable & Sendable, Output: Encodable & Sendable>(
        _ path: String, _ input: Input, reply: Output, wrapped: Bool = true,
        send: @MainActor (Input) async throws -> Output
    ) async throws {
        let bare = try AppJSON.encoder().encode(input)
        let value = try JSONSerialization.jsonObject(with: bare)
        let expected: Any = wrapped ? ["explicitInput": value] : value
        let expectedBytes = try JSONSerialization.data(withJSONObject: expected, options: .sortedKeys)
        for status in [200, 400] {
            let data = try status == 200 ? AppJSON.encoder().encode(reply) : AppJSON.encoder().encode(["message": "Rejected"])
            HomeEnvelopeTransport.exchange.withLock { $0 = .init(status: status, response: data) }
            do {
                _ = try await send(input)
                #expect(status == 200)
            } catch ServerError.response(400, _) {
                #expect(status == 400)
            }
            let posts = HomeEnvelopeTransport.exchange.withLock { $0.posts }
            try #require(posts.count == 1, "Unexpected request count for \(path) after HTTP \(status)")
            let post = posts[0]
            #expect(post.path == "/api/v1/home/" + path)
            let root = try JSONSerialization.jsonObject(with: post.body)
            let actual = try JSONSerialization.data(withJSONObject: root, options: .sortedKeys)
            #expect(actual == expectedBytes)
            // A host expecting the old unwrapped schema must not decode
            // a fresh command as an old request with silently dropped fields.
            let legacy = try? AppJSON.decoder().decode(Input.self, from: post.body)
            #expect((legacy == nil) == wrapped)
        }
    }

    @Test func structuredCommandsAreWrappedButExistingActionsAndClaimsStayBare() async throws {
        try await withServer { api in
            let snapshot = HomeAgentSnapshot(workspaceID: workspace, revision: 12)
            var ask = HomeAgentAction(workspaceID: workspace, action: .ask)
            ask.conversationID = UUID()
            ask.language = "zh"
            #expect(ask.inputPolicyVersion == AppState.currentInputPolicy)
            ask.scopeQuery = .start(status: .queued, revision: 10)
            try await check("action", ask, reply: snapshot, send: api.action)
            ask.scopeQuery = .more(turn: 0, revision: 11)
            try await check("action", ask, reply: snapshot, send: api.action)
            ask.scopeQuery = nil
            ask.scopeEdit = .init(revision: 11, turn: 0, origin: .device(device), target: .unrestricted)
            try await check("action", ask, reply: snapshot, send: api.action)

            for action: HomeAgentAction.Action in [.read, .claim, .delivered, .failed, .dismiss] {
                var input = HomeAgentAction(workspaceID: workspace, action: action)
                input.itemID = "synthetic-item"
                input.version = "v1"
                if action == .claim {
                    try await check("claim", input, reply: HomeAgentClaim(granted: true), wrapped: false, send: api.claim)
                } else {
                    try await check("action", input, reply: snapshot, wrapped: false, send: api.action)
                }
            }
        }
    }

    @Test func retiredQuestionsAndAmbiguousCommandsCannotReachTransport() async throws {
        try await withServer { api in
            HomeEnvelopeTransport.exchange.withLock { $0 = .init(status: 500, response: Data()) }
            let text = "仅本机。\nDo not delegate. Cafe\u{301}.\n诊断构建失败。"
            var input = HomeAgentAction(workspaceID: workspace, action: .ask)
            input.conversationID = UUID()
            input.language = "zh"
            await #expect(throws: CancellationError.self) { try await api.action(input) }
            input.question = text
            await #expect(throws: CancellationError.self) { try await api.action(input) }
            input.scopeQuery = .start(status: .queued, revision: 10)
            await #expect(throws: CancellationError.self) { try await api.action(input) }
            input.scopeEdit = .init(revision: 10, turn: 0, origin: .device(device), target: .unrestricted)
            input.question = nil
            await #expect(throws: CancellationError.self) { try await api.action(input) }
            input.scopeQuery = nil
            input.question = text
            await #expect(throws: CancellationError.self) { try await api.action(input) }
            var other = HomeAgentAction(workspaceID: workspace, action: .read)
            other.question = text
            await #expect(throws: CancellationError.self) { try await api.action(other) }
            other.question = nil
            other.scopeQuery = .start(status: .queued, revision: 10)
            await #expect(throws: CancellationError.self) { try await api.action(other) }
            other.scopeQuery = nil
            other.scopeEdit = input.scopeEdit
            await #expect(throws: CancellationError.self) { try await api.action(other) }
            await #expect(throws: CancellationError.self) { try await api.claim(input) }
            var claim = HomeAgentAction(workspaceID: workspace, action: .claim)
            claim.question = text
            await #expect(throws: CancellationError.self) { try await api.claim(claim) }
            claim.question = nil
            claim.scopeEdit = input.scopeEdit
            await #expect(throws: CancellationError.self) { try await api.claim(claim) }
            claim.scopeEdit = nil
            claim.scopeQuery = .start(status: .queued, revision: 10)
            await #expect(throws: CancellationError.self) { try await api.claim(claim) }
            let posts = HomeEnvelopeTransport.exchange.withLock { $0.posts }
            #expect(posts.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func versionOneRefusalAtTheSameAddressKeepsTheQuestion(_ atConfirmation: Bool) async throws {
        let desktop = Workspace(preview: true)
        defer { desktop.home.disconnect() }
        var state = AppState()
        state.inputPolicyVersion = AppState.currentInputPolicy
        let connection = CloudPreviewData.save(.chatGPTSubscription, to: &state)
        _ = state.enableCloudConnection(connection)
        let model = try #require(state.chatModels.first)
        let route = try #require(state.researchRoute(model.id))
        let chat = Chat(title: "Harbor", role: .task)
        state.chats = [chat]
        desktop.state = state
        let text = "诊断 Cafe\u{301} 为什么无法启动。"
        try await withServer(attaching: desktop) { server in
            let api = try #require(server.research)
            var snapshot = HomeAgentSnapshot(workspaceID: workspace, revision: 1)
            snapshot.research = []
            let research = HomeResearchAPI(preview: { proposal in
                let review = HomeResearchReview(proposal: proposal, token: UUID(), chatTitle: chat.title,
                    route: route, contextRevision: 8, preferenceRevision: state.settings.preferenceRevision)
                let bytes = try AppJSON.encoder().encode(review)
                HomeEnvelopeTransport.exchange.withLock {
                    $0 = .init(status: 200, response: bytes, acceptedPolicy: atConfirmation ? AppState.currentInputPolicy : 1)
                }
                return try await api.preview(proposal)
            }, confirm: api.confirm, detail: api.detail, cancel: api.cancel)
            desktop.home.connect(workspaceID: workspace, deviceID: device, revision: snapshot.revision,
                api: .init(fetch: { snapshot }, action: server.action, claim: server.claim, research: research),
                notices: .disabled)
            for _ in 0..<200 where desktop.home.snapshot == nil { try await Task.sleep(for: .milliseconds(5)) }
            let draft = HomeResearchDraft()
            draft.show(in: desktop)
            draft.chatID = chat.id
            draft.modelID = model.id
            draft.question = text
            try #require(draft.canPrepare(in: desktop))
            await draft.prepare(in: desktop)
            if atConfirmation {
                let review = try #require(draft.review)
                try #require(draft.canConfirm(review, in: desktop))
                HomeEnvelopeTransport.exchange.withLock { $0.acceptedPolicy = 1 }
                await draft.confirm(review, in: desktop)
                await draft.confirm(review, in: desktop)
            }
            let exchange = HomeEnvelopeTransport.exchange.withLock { $0 }
            let expected = atConfirmation ? ["preview", "confirm"] : ["preview"]
            #expect(exchange.posts.map(\.path) == expected.map { "/api/v1/home/research/" + $0 })
            #expect(exchange.declined == 1)
            for post in exchange.posts {
                let root = try #require(try JSONSerialization.jsonObject(with: post.body) as? [String: Any])
                try #require(Set(root.keys) == ["explicitInput"])
                let input = try #require(root["explicitInput"] as? [String: Any])
                let proposal = input["proposal"] as? [String: Any] ?? input
                #expect(proposal["inputPolicyVersion"] as? Int == AppState.currentInputPolicy)
                let sent = try #require(proposal["question"] as? String)
                #expect(sent.utf8.elementsEqual(text.utf8))
            }
            #expect(draft.failure != nil && draft.review == nil && draft.pending == nil)
            #expect(draft.question.utf8.elementsEqual(text.utf8) && draft.canPrepare(in: desktop))
            #expect(desktop.home.snapshot?.research?.isEmpty == true)
        }
    }

    @Test func researchPreviewAndConfirmationUseTheSameExplicitBoundary() async throws {
        var app = AppState()
        let connection = CloudPreviewData.save(.chatGPTSubscription, to: &app)
        _ = app.enableCloudConnection(connection)
        let model = try #require(app.chatModels.first)
        let route = try #require(app.researchRoute(model.id))
        let chat = UUID()
        let sources = ["青杉 57 元", "Cafe\u{301} 61 EUR"].enumerated().map { index, text in
            var source = WorkspaceSource(workspace: workspace, area: nil, chat: UUID(), kind: .message, id: UUID(),
                                         version: index + 1, position: MessageRole.user.rawValue,
                                         fingerprint: "synthetic-\(index)", localOnly: false)
            source.signature = "fixture-\(index)"
            return HomeResearchMaterial(source: source, title: "Offer \(index + 1)", text: text)
        }
        try await withServer { home in
            let api = try #require(home.research)
            let search = try #require(api.search)
            let lookup = HomeResearchSourceRequest(workspaceID: workspace, chatID: chat, modelID: model.id, query: "Offer")
            try await check("research/compare/search", lookup, reply: sources, wrapped: false, send: search)

            for mode in ["question", "compare", "automatic", "separate"] {
                let materials = mode == "question" ? nil : sources
                let question = "Compare the amounts in the medical records.\n只给主答。"
                let path: String
                let preview: @MainActor (HomeResearchProposal) async throws -> HomeResearchReview
                let confirm: @MainActor (HomeResearchReview) async throws -> HomeResearchSummary
                var delivery: ComparisonDelivery?
                switch mode {
                case "question":
                    path = "research/"
                    preview = api.preview
                    confirm = api.confirm
                case "compare":
                    path = "research/compare/"
                    preview = try #require(api.comparePreview)
                    confirm = try #require(api.compareConfirm)
                default:
                    path = "research/compare/scoped/"
                    preview = try #require(api.subagentPreview)
                    confirm = try #require(api.subagentConfirm)
                    var draft = ComparisonDraft(question: question + "\nLocal draft 931.",
                                                originals: sources.map(\.text), mode: .home)
                    draft.choices = [.checksAndMain, .main, .withheld]
                    draft.separateChecks = mode == "separate"
                    delivery = try #require(draft.delivery)
                    #expect(delivery?.separateChecks == (mode == "separate"))
                }
                let proposal = HomeResearchProposal(workspaceID: workspace, requestID: UUID(), chatID: chat,
                    modelID: model.id, question: delivery?.question(for: .answer) ?? question,
                    sources: materials?.map(\.source), subagents: delivery == nil ? nil : .v2, delivery: delivery)
                #expect(proposal.inputPolicyVersion == AppState.currentInputPolicy)
                let review = HomeResearchReview(proposal: proposal, token: UUID(), chatTitle: "Synthetic",
                    route: route, contextRevision: 8, preferenceRevision: app.settings.preferenceRevision,
                    materials: materials)
                let reference = HomeResearchReference(workspaceID: workspace, taskID: UUID(), requestID: proposal.requestID)
                let message = ChatSubmission.messageID(device: device, chat: chat, request: proposal.requestID)
                let receipt = HomeResearchSummary(reference: reference, chatID: chat, chatTitle: review.chatTitle,
                    inputMessageID: message, route: route, contextRevision: review.contextRevision, status: .running,
                    dispatched: false, updatedAt: .now, subagents: proposal.subagents)
                try await check(path + "preview", proposal, reply: review, send: preview)
                try await check(path + "confirm", review, reply: receipt, send: confirm)
                let detail = HomeResearchDetail(summary: receipt, question: proposal.question, answer: nil, materials: materials)
                try await check("research/detail", reference, reply: detail, wrapped: false, send: api.detail)
                try await check("research/cancel", reference, reply: receipt, wrapped: false, send: api.cancel)
            }
        }
    }
}
#endif
