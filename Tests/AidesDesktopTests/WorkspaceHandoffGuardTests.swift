#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

// Use the serialized peer suite. Only the submission to the in-process
// transport is observable here, not source authorization on a real host.
extension MessageLocationTests {
    @Test(arguments: [false, true], [false, true])
    func legacyHandoffStaysInDraftUntilExplicitRemoval(_ cloud: Bool, separateDraft: Bool) async throws {
        let peer = try FollowWindowPeer(cloud: cloud)
        defer { peer.close() }
        if !cloud {
            peer.model = ModelProfile(name: "Synthetic MLX", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
            peer.state.models = [peer.model]
            peer.state.supportsLocalSolo = true
        }
        let here = Area(name: "Planning", icon: .folder, sortOrder: 0)
        let owner = Area(name: "Supplies", icon: .briefcase, sortOrder: 1)
        let first = Chat(title: "Inventory", role: .task, areaID: owner.id)
        let second = Chat(title: first.title, role: .task, areaID: owner.id)
        peer.state.areas = [here, owner]
        peer.state.chats[0].areaID = here.id
        peer.state.chats[0].modelID = peer.model.id
        peer.state.chats[0].messages = []
        peer.state.chats += [first, second]
        peer.state.tasks = []

        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                           device: peer.device, local: !cloud)
            workspace.files.stop()
            let chat = peer.chat.id
            let draft = separateDraft ? UUID() : chat
            let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            workspace.chatRoutesSeen[draft] = target.route
            var source = WorkspaceSource(workspace: peer.cursor.workspaceID, area: owner.id, kind: .record,
                                         id: UUID(), version: 3, fingerprint: "synthetic", localOnly: false)
            source.signature = Data(repeating: 0x19, count: 32).base64EncodedString()
            let document = TurnOption(UUID(), .reference, "List", "Example", eligible: true)
            let options = ContextOptions(revision: 5, items: [document], supportsWorkspaceSearch: true)
            var base = target.initialSelection(options.revision)
            base.documents = [document.id]
            base.approved = [document.id]
            let reference = try #require(WorkspaceLookup.reference(source, to: base, from: target.area, in: workspace.state))
            try #require(target.accepts(reference, in: options))

            // An otherwise valid reference can acquire an old destination
            // in another editor after the composer captured its approval.
            workspace.turnSelections[draft] = reference
            let approval = workspace.submissionApproval(for: peer.chat)
            var edited = reference
            for (destination, hasSource, text) in [(first.id, true, "Update the list."),
                                                   (first.id, false, "See the list."),
                                                   (second.id, true, "只引用这份清单。")] {
                edited.handoffChatID = destination
                edited.workspaceSources = hasSource ? [source] : nil
                workspace.turnSelections[draft] = edited
                let sent = await workspace.send(text, in: chat, modelID: peer.model.id, approveCloud: cloud,
                                                draftID: draft, approval: approval)
                #expect(!sent && workspace.error != nil)
                #expect(peer.initialBodies.isEmpty && peer.attempts.isEmpty && peer.contextRequests == 0)
                #expect(workspace.pendingSubmission(in: chat) == nil)
                #expect(ChatReviewBaseline(edited).matches(workspace.turnSelections[draft]))
            }

            workspace.turnSelections[draft]?.removeLegacyHandoff()
            let retained = try #require(workspace.turnSelections[draft])
            try #require(ChatReviewBaseline(base).matches(retained))
            let picked = try #require(WorkspaceLookup.reference(source, to: retained, from: target.area, in: workspace.state))
            workspace.turnSelections[draft] = picked
            try #require(peer.initialBodies.isEmpty)
            let message = "只引用这份清单。"
            let sent = await workspace.send(message, in: chat, modelID: peer.model.id, approveCloud: cloud, draftID: draft)
            try #require(sent && peer.initialBodies.count == 1)
            struct Body: Decodable { let text: String; let selection: TurnSelection; let expectedRoute: ChatModelRoute }
            let body = try AppJSON.decoder().decode(Body.self, from: peer.initialBodies[0])
            #expect(body.text == message && body.expectedRoute == target.route)
            #expect(body.selection.handoffChatID == nil && body.selection.workspaceSources == [source])
            #expect(body.selection.documents == [document.id] && body.selection.approved == [document.id])
            #expect(workspace.turnSelections[draft] == nil)
        }
    }
}
#endif
