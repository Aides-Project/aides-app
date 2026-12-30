#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

private final class TurnProjectionPeer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "127.0.0.1",
              request.value(forHTTPHeaderField: ChatPresentationProtocol.header) == "1",
              request.value(forHTTPHeaderField: ChatPresentationProtocol.turnHeader) == "1",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic" else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }

        var headers = [String: String]()
        if url.lastPathComponent != "missing-base" { headers[ChatPresentationProtocol.header] = "1" }
        if url.lastPathComponent != "old" {
            headers[ChatPresentationProtocol.turnHeader] = url.lastPathComponent == "future" ? "2" : "1"
        }
        var message = Message("Reply", role: .assistant)
        message.turnIdentity = ChatTurnIdentity(workspaceID: UUID(), areaID: nil, projectID: nil,
                                               chatID: UUID(), originMessageID: UUID(),
                                               taskID: message.id, attemptID: UUID())
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers),
              let data = try? AppJSON.encoder().encode(message) else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

struct ChatTurnTransportTests {
    @MainActor @Test(.enabled(if: ChatPresentationMode.enabled))
    func responseMustAcknowledgeTheTurnProtocolEachTime() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TurnProjectionPeer.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = try ServerClient(endpoint: ServerEndpoint("http://127.0.0.1:8317"),
                                      credential: .init(token: "synthetic", deviceID: UUID()))
        try await ServerClient.$testSession.withValue(session) {
            for path in ["current", "old", "missing-base", "future", "current"] {
                let answer: Message = try await client.get([path])
                #expect(answer.text == "Reply")
                #expect((answer.turnIdentity?.taskID == answer.id) == (path == "current"))
            }
        }
    }
}

// The peer is shared by the serialized submission tests. Exercise the
// actual disconnect and sync-bootstrap paths without a live host.
extension MessageLocationTests {
    @Test func disconnectRetainsRestrictionsWithoutKeepingSourceGrants() async throws {
        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                           device: peer.device)
            workspace.files.stop()
            let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            let base = target.initialSelection(8)
            var restricted = base, lookup = base, tool = base, mixed = target.messageOnlySelection(8)
            restricted.documents = [UUID()]
            restricted.approved = restricted.documents
            restricted.selectedOnly = true
            lookup.lookup = true
            let offer = AgentToolOffer(host: peer.device, account: "synthetic", searchProvider: "fixture",
                                       workspace: peer.cursor.workspaceID)
            tool.agentTools = AgentToolGrant(offer: offer, web: true, terminal: true)
            mixed.lookup = true
            var legacyDestination = base, legacyAction = base
            legacyDestination.handoffChatID = UUID()
            legacyAction.areaChange = .markRead
            let staged = [peer.chat.id: restricted, UUID(): lookup, UUID(): tool, UUID(): mixed,
                          UUID(): legacyDestination, UUID(): legacyAction]
            workspace.turnSelections = staged
            workspace.stopTestPeer()
            #expect(workspace.turnSelections.isEmpty && !workspace.isConnected)
            #expect(!workspace.hasRetiredSources(in: UUID()))
            for id in staged.keys {
                #expect(workspace.hasRetiredSources(in: id))
                workspace.clearSources(in: id)
                #expect(!workspace.hasRetiredSources(in: id))
            }
            #expect(peer.initialBodies.isEmpty && peer.attempts.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func restartCannotConvertRestrictedDraftToOrdinaryInput(_ following: Bool) async throws {
        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        if !following { peer.state.tasks = [] }
        peer.waitForRestart = true
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                           device: peer.device)
            workspace.files.stop()
            let id = peer.chat.id
            let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            let item = TurnOption(UUID(), .reference, "Synthetic", "Preview", eligible: true)
            let options = ContextOptions(revision: 8, items: [item], supportsSelectedOnly: true, supportsMessageOnly: true)
            peer.contextOptions = options
            var choice = target.initialSelection(options.revision)
            choice.documents = [item.id]
            choice.approved = [item.id]
            choice.selectedOnly = true
            try #require(target.accepts(choice, in: options))
            workspace.turnSelections[id] = choice
            workspace.chatRoutesSeen[id] = target.route
            let old = workspace.connectionRevision
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while peer.resumeChanges == nil && clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let resume = try #require(peer.resumeChanges)
            peer.waitForRestart = false
            let cursor = SyncCursor(workspaceID: peer.cursor.workspaceID, generation: UUID(), position: 0)
            peer.restart = SyncBootstrap(state: peer.state, cursor: cursor, progress: [])
            try resume()
            peer.resumeChanges = nil
            while workspace.connectionRevision == old && clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            workspace.files.stop()
            try #require(workspace.connectionRevision > old && peer.restart == nil && workspace.acceptsCurrentInput)
            try #require(workspace.turnSelections[id] == nil && workspace.hasRetiredSources(in: id))
            let current = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            try #require(current.route == target.route)
            #expect(workspace.chatRoutesSeen[id] == current.route)
            let text = "Use the private copy."
            if following {
                let live = try #require(ChatFollowUpTarget(task: peer.task, chat: peer.chat, state: workspace.state,
                                                          workspaceID: workspace.currentWorkspaceID, route: current.route))
                let session = try #require(ChatSession(workspace))
                let review = try #require(ChatFollowUpReview(target: live, mode: .queue, text: text, session: session))
                #expect(await !workspace.sendFollowUp(text, to: live, mode: .queue, review: review))
            } else {
                #expect(await !workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true))
            }
            #expect(workspace.hasRetiredSources(in: id) && workspace.error != nil)
            #expect(peer.initialBodies.isEmpty && peer.attempts.isEmpty)
            #expect(workspace.pendingSubmission(in: id) == nil && workspace.pendingFollowUps[id] == nil)
            workspace.clearSources(in: id)
            #expect(!workspace.hasRetiredSources(in: id) && peer.initialBodies.isEmpty && peer.attempts.isEmpty)
            if !following {
                let fresh = current.messageOnlySelection(options.revision)
                try #require(current.accepts(fresh, in: options))
                workspace.turnSelections[id] = fresh
                try #require(await workspace.send(text, in: id, modelID: peer.model.id, approveCloud: true))
                #expect(peer.initialPaths == ["/api/v1/chats/\(id.uuidString)/message-only"])
                struct Body: Decodable { let text: String; let selection: TurnSelection }
                let body = try AppJSON.decoder().decode(Body.self, from: #require(peer.initialBodies.first))
                #expect(body.text.utf8.elementsEqual(text.utf8) && ChatReviewBaseline(fresh).matches(body.selection))
            }
        }
    }
}
#endif
