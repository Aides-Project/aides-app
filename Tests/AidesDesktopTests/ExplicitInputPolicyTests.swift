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
#endif
