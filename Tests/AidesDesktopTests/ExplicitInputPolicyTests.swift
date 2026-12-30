#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

// Keep the URLProtocol peer serialized with the rest of its callers. Check
// actual submissions and readbacks separately from what the composer shows.
extension MessageLocationTests {
    private func withInputPolicyPeer(cloud: Bool, active: Bool = false,
                                     _ check: @MainActor (Workspace, FollowWindowPeer, ChatTurnTarget) async throws -> Void) async throws {
        let peer = try FollowWindowPeer(cloud: cloud)
        defer { peer.close() }
        peer.state.inputPolicyVersion = AppState.currentInputPolicy
        if !cloud {
            peer.model = ModelProfile(name: "Synthetic MLX", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
            peer.state.models = [peer.model]
            peer.state.supportsLocalSolo = true
            peer.state.chats[0].modelID = peer.model.id
            peer.state.tasks[0].modelID = peer.model.id
        }
        if !active {
            peer.state.chats[0].messages = []
            peer.state.tasks = []
        }
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                           device: peer.device, local: !cloud)
            workspace.files.stop()
            let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            workspace.chatRoutesSeen[peer.chat.id] = target.route
            try await check(workspace, peer, target)
        }
    }

    private struct PolicyBody: Decodable {
        let inputPolicyVersion: Int
        let text: String
        let expectedRoute: ChatModelRoute
        let approveCloud: Bool
        let selection: TurnSelection?
    }

    /// The client retains its version-1 snapshot and authenticated lease.
    /// Replace only the HTTP responder for the same address. It sees the
    /// wire bytes, but a legacy root decoder must not bind the draft.
    private func rejectedPolicyPost(_ peer: FollowWindowPeer, action: String, status: Int,
                                    send: @MainActor () async throws -> Void) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DowngradedInputTransport.self]
        configuration.timeoutIntervalForRequest = 2
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        let priorAttempts = peer.attempts
        var posts = [(String, Data)]()
        DowngradedInputTransport.reject = { url, body in
            guard url.host?.lowercased() == peer.device.uuidString.lowercased() + ".example.invalid",
                  url.query == nil else { throw ServerError.invalidAddress }
            posts.append((url.path, body))
            return status
        }
        defer {
            DowngradedInputTransport.reject = nil
            session.invalidateAndCancel()
        }
        peer.state.inputPolicyVersion = nil
        try await ServerClient.$testSession.withValue(session) { try await send() }
        try #require(posts.map { $0.0 } == ["/api/v1/chats/\(peer.chat.id.uuidString)/\(action)"])
        #expect(peer.initialBodies.isEmpty && peer.attempts == priorAttempts)
        return posts[0].1
    }

    private func explicitPayload(_ raw: Data) throws -> Data {
        // Even this permissive subset of both older schemas needs top-level text.
        struct LegacyInput: Decodable { let text: String }
        let fields = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        try #require(Set(fields.keys) == ["explicitInput"])
        let decodedByOldHost = try? AppJSON.decoder().decode(LegacyInput.self, from: raw)
        #expect(decodedByOldHost == nil)
        let value = try #require(fields["explicitInput"] as? [String: Any])
        let inner = try JSONSerialization.data(withJSONObject: value)
        _ = try AppJSON.decoder().decode(LegacyInput.self, from: inner)
        return inner
    }

    enum DowngradeRoute: CaseIterable { case ordinary, selected, messageOnly, queue, steer }

    @Test(arguments: [false, true], DowngradeRoute.allCases)
    func explicitInputSameAddressDowngrade(_ cloud: Bool, route: DowngradeRoute) async throws {
        let following = route == .queue || route == .steer
        try await withInputPolicyPeer(cloud: cloud, active: following) { workspace, peer, target in
            let id = peer.chat.id
            let text = "按原文保留这一句。\nNo change to the selected route."
            let previous = peer.chat.messages
            if following {
                let mode: ChatFollowUpMode = route == .queue ? .queue : .steer
                let live = try #require(ChatFollowUpTarget(task: peer.task, chat: peer.chat, state: workspace.state,
                                                          workspaceID: workspace.currentWorkspaceID, route: target.route))
                var review: ChatFollowUpReview?
                if cloud {
                    let session = try #require(ChatSession(workspace))
                    review = ChatFollowUpReview(target: live, mode: mode, text: text, session: session)
                    try #require(review != nil)
                }
                let data = try await rejectedPolicyPost(peer, action: "follow-ups", status: 400) {
                    #expect(await !workspace.sendFollowUp(text, to: live, mode: mode, review: review))
                }
                let direct = try? AppJSON.decoder().decode(ChatFollowUpRequest.self, from: data)
                #expect(direct == nil)
                let request = try AppJSON.decoder().decode(ChatFollowUpRequest.self, from: explicitPayload(data))
                #expect(request.inputPolicyVersion == 1 && request.text.utf8.elementsEqual(text.utf8))
                #expect(request.mode == mode && request.expectedRoute == target.route && request.approveCloud == cloud)
                #expect(request.chatID == id && request.taskID == live.taskID)
            } else {
                let action: String
                if route == .messageOnly {
                    workspace.turnSelections[id] = target.messageOnlySelection(8)
                    action = "message-only"
                } else if route == .selected {
                    let item = TurnOption(UUID(), .reference, "List", "Preview", eligible: true)
                    let options = ContextOptions(revision: 8, items: [item], supportsSelectedOnly: true)
                    var choice = target.initialSelection(options.revision)
                    choice.documents = [item.id]
                    choice.approved = [item.id]
                    choice.useOnlyMaterial(true)
                    try #require(target.accepts(choice, in: options))
                    workspace.turnSelections[id] = choice
                    action = "selected-messages"
                } else {
                    action = cloud ? "messages" : "local-reply"
                }
                let baseline = ChatReviewBaseline(workspace.turnSelections[id])
                let data = try await rejectedPolicyPost(peer, action: action, status: route == .ordinary ? 400 : 404) {
                    #expect(await !workspace.send(text, in: id, modelID: peer.model.id, approveCloud: cloud))
                }
                let inner = route == .messageOnly ? data : try explicitPayload(data)
                let request = try AppJSON.decoder().decode(PolicyBody.self, from: inner)
                #expect(request.inputPolicyVersion == 1 && request.text.utf8.elementsEqual(text.utf8))
                #expect(request.expectedRoute == target.route && request.approveCloud == cloud)
                #expect((request.selection?.messageOnly == true) == (route == .messageOnly))
                #expect((request.selection?.selectedOnly == true) == (route == .selected))
                #expect(baseline.matches(workspace.turnSelections[id]))
            }
            #expect(workspace.error != nil && workspace.pendingSubmission(in: id) == nil)
            #expect(workspace.pendingFollowUps[id] == nil && workspace.state.chats.first?.messages == previous)
        }
    }

    @Test func missingAuthorizationInvalidatesAlreadyRenderedRetryAndRebind() async throws {
        try await withInputPolicyPeer(cloud: false, active: true) { workspace, peer, _ in
            let id = peer.task.id
            workspace.state.tasks[0].status = .waiting
            workspace.state.tasks[0].error = RunSummary.reselectModelAndSources
            // The wording alone doesn't identify an old request.
            try #require(!workspace.state.tasks[0].needsFreshMessage)
            workspace.state.tasks[0].reselectForNewMessage = true
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DowngradedInputTransport.self]
            let session = URLSession(configuration: config)
            var posts = [String]()
            DowngradedInputTransport.reject = { url, _ in
                posts.append(url.path)
                return 409
            }
            defer {
                DowngradedInputTransport.reject = nil
                session.invalidateAndCancel()
            }
            await ServerClient.$testSession.withValue(session) {
                await workspace.resume(id, after: 3)
                await workspace.rebindReplyModel(id, to: UUID())
                #expect(posts.isEmpty)
                // The same transport sees an actual retry of an eligible task.
                workspace.state.tasks[0].reselectForNewMessage = false
                await workspace.resume(id, after: 3)
                #expect(posts == ["/api/v1/tasks/\(id.uuidString)/resume"])
                workspace.state.tasks[0].reselectForNewMessage = nil
                await workspace.rebindReplyModel(id, to: UUID())
                #expect(posts.last == "/api/v1/tasks/\(id.uuidString)/model" && posts.count == 2)
            }
        }
    }

    @Test func explicitInputWithdrawalStaysReadableOnTheOldHost() async throws {
        try await withInputPolicyPeer(cloud: false, active: true) { workspace, peer, target in
            let live = try #require(ChatFollowUpTarget(task: peer.task, chat: peer.chat, state: workspace.state,
                                                      workspaceID: workspace.currentWorkspaceID, route: target.route))
            let queued = live.request(UUID(), mode: .queue, text: "Queued before the downgrade.")
            let status = try peer.receive(queued)
            try #require(status == 200)
            peer.state.inputPolicyVersion = nil
            workspace.state = peer.state
            let item = try #require(peer.state.chatFollowUps.first)
            let expected = try #require(item.withdrawal(in: workspace.state, workspace: workspace.currentWorkspaceID))
            let data = try await rejectedPolicyPost(peer, action: "withdraw-follow-up", status: 409) {
                await workspace.withdrawFollowUp(item)
            }
            let fields = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(Set(fields.keys) == ["workspaceID", "chatID", "taskID", "id", "queuedTaskID"])
            let withdrawal = try AppJSON.decoder().decode(ChatFollowUpWithdrawal.self, from: data)
            #expect(withdrawal == expected && workspace.state.chatFollowUps.first?.status == .queued)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func explicitInputOrdinary(_ cloud: Bool, document: Bool) async throws {
        try await withInputPolicyPeer(cloud: cloud) { workspace, peer, target in
            let id = peer.chat.id
            let item = TurnOption(UUID(), .reference, "Synthetic", "Preview", eligible: true)
            let options = ContextOptions(revision: 4, items: [item], supportsMessageOnly: true)
            peer.contextOptions = options
            if document {
                var selection = target.initialSelection(options.revision)
                selection.documents = [item.id]
                selection.approved = [item.id]
                try #require(target.accepts(selection, in: options))
                workspace.turnSelections[id] = selection
            }
            let before = ChatReviewBaseline(workspace.turnSelections[id])
            let text = "请原样写下「仅本机，不要查找」。\nKeep the words “do not share” unchanged."
            for version in [nil, 0, 2] as [Int?] {
                workspace.state.inputPolicyVersion = version
                peer.state.inputPolicyVersion = version
                let sent = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: cloud)
                #expect(!sent && peer.initialBodies.isEmpty && peer.attempts.isEmpty)
                #expect(workspace.pendingSubmission(in: id) == nil)
                #expect(before.matches(workspace.turnSelections[id]))
            }
            workspace.state.inputPolicyVersion = AppState.currentInputPolicy
            peer.state.inputPolicyVersion = AppState.currentInputPolicy
            let probes = peer.contextRequests
            try #require(await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: cloud))
            try #require(peer.initialBodies.count == 1 && peer.contextRequests == probes)
            let body = try AppJSON.decoder().decode(PolicyBody.self, from: peer.initialBodies[0])
            #expect(body.inputPolicyVersion == 1 && body.text.utf8.elementsEqual(text.utf8))
            #expect(body.approveCloud == cloud && body.expectedRoute == target.route)
            #expect(body.selection?.documents == (document ? [item.id] : nil))
            #expect(body.selection?.approved == (document ? [item.id] : nil))
            let action = cloud || document ? "messages" : "local-reply"
            #expect(peer.initialPaths == ["/api/v1/chats/\(id.uuidString)/\(action)"])
        }
    }

    @Test(arguments: [false, true], [false, true])
    func explicitInputLegacyMessageOnly(_ cloud: Bool, missingRoute: Bool) async throws {
        try await withInputPolicyPeer(cloud: cloud) { workspace, peer, target in
            let id = peer.chat.id
            let options = ContextOptions(revision: 8, items: [], supportsMessageOnly: true)
            peer.contextOptions = options
            let choice = target.messageOnlySelection(options.revision)
            try #require(target.accepts(choice, in: options))
            workspace.turnSelections[id] = choice
            let text = "Use just this message. 不添加任何背景。"
            workspace.state.inputPolicyVersion = 2
            peer.state.inputPolicyVersion = 2
            #expect(await !workspace.send(text, in: id, modelID: peer.model.id, approveCloud: cloud))
            #expect(peer.initialBodies.isEmpty && ChatReviewBaseline(choice).matches(workspace.turnSelections[id]))
            peer.missingMessageOnlyRoute = missingRoute
            workspace.state.inputPolicyVersion = nil
            peer.state.inputPolicyVersion = nil
            let sent = await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: cloud)
            #expect(sent == !missingRoute)
            try #require(peer.initialPaths == ["/api/v1/chats/\(id.uuidString)/message-only"])
            let body = try AppJSON.decoder().decode(PolicyBody.self, from: #require(peer.initialBodies.first))
            #expect(body.inputPolicyVersion == 1 && body.text.utf8.elementsEqual(text.utf8))
            #expect(body.selection?.messageOnly == true && body.selection?.compatibleWithMessageOnly == true)
            if missingRoute { #expect(ChatReviewBaseline(choice).matches(workspace.turnSelections[id])) }
        }
    }

    @Test(arguments: [false, true], [ChatFollowUpMode.queue, .steer])
    func explicitInputFollowUpAndReceipt(_ cloud: Bool, mode: ChatFollowUpMode) async throws {
        try await withInputPolicyPeer(cloud: cloud, active: true) { workspace, peer, turn in
            let id = peer.chat.id
            let target = try #require(ChatFollowUpTarget(task: peer.task, chat: peer.chat, state: workspace.state,
                                                        workspaceID: workspace.currentWorkspaceID, route: turn.route))
            let session = try #require(ChatSession(workspace))
            let text = "保留这一行。\nPlease keep the previous date."
            for version in [nil, 0, 2, AppState.currentInputPolicy] as [Int?] {
                // A cloud review obtained before a downgrade cannot approve
                // new text on a host with incompatible input semantics.
                workspace.state.inputPolicyVersion = AppState.currentInputPolicy
                var review: ChatFollowUpReview?
                if cloud {
                    review = ChatFollowUpReview(target: target, mode: mode, text: text, session: session)
                    try #require(review != nil)
                }
                workspace.state.inputPolicyVersion = version
                peer.state.inputPolicyVersion = version
                let current = version == AppState.currentInputPolicy
                peer.loseAcknowledgement = current
                peer.offlineReadback = current
                let sent = await workspace.sendFollowUp(text, to: target, mode: mode, review: review)
                #expect(!sent && peer.initialBodies.isEmpty)
                if !current {
                    #expect(peer.attempts.isEmpty && workspace.pendingFollowUps[id] == nil)
                }
            }
            try #require(peer.attempts.count == 1 && peer.readFailures > 0)
            let request = peer.attempts[0]
            #expect(request.inputPolicyVersion == 1 && request.text.utf8.elementsEqual(text.utf8))
            #expect(request.mode == mode && request.expectedRoute == turn.route && request.approveCloud == cloud)
            let pending = try #require(workspace.pendingFollowUps[id])
            try #require(pending.id == request.requestID)
            peer.offlineReadback = false
            workspace.state.inputPolicyVersion = nil
            peer.state.inputPolicyVersion = nil
            try #require(await workspace.checkFollowUp(pending))
            #expect(workspace.pendingFollowUps[id] == nil && pending.confirmed(in: workspace.state))
            #expect(peer.attempts.count == 1 && peer.initialBodies.isEmpty)
        }
    }
}

/// Capture bytes before any helper can unwrap them, including a retry to a
/// different route. The process never reaches an HTTP server.
private final class DowngradedInputTransport: URLProtocol, @unchecked Sendable {
    @MainActor static var reject: (@MainActor (URL, Data) throws -> Int)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    private struct Delivery: Sendable {
        let owner: DowngradedInputTransport
        @MainActor func run() {
            do { try owner.deliver() }
            catch { owner.client?.urlProtocol(owner, didFailWithError: error) }
        }
    }

    override func startLoading() {
        let delivery = Delivery(owner: self)
        Task { @MainActor in delivery.run() }
    }

    @MainActor private func deliver() throws {
        guard request.httpMethod == "POST", let url = request.url, let reject = Self.reject,
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic" else {
            throw ServerError.invalidAddress
        }
        let status = try reject(url, body())
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else { throw ServerError.invalidResponse }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"reason":"Unsupported submission"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { throw ServerError.invalidResponse }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 1024)
        while data.count < 65536 {
            let n = stream.read(&bytes, maxLength: 1024)
            if n == 0 { return data }
            guard n > 0 else { break }
            data.append(contentsOf: bytes.prefix(n))
        }
        throw ServerError.invalidResponse
    }
}
#endif
