#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

extension FollowUpInteractionTests {
    // Exercise Workspace.send and sendFollowUp through their real encoders.
    // FollowUpCloudTests verifies the same shapes at the server's outbound boundary.
    @Test(arguments: [ChatFollowUpMode.queue, .steer], [false, true])
    func desktopCloudPreferenceIsSeparateFromMessageApproval(_ mode: ChatFollowUpMode, _ share: Bool) async throws {
        struct Submission: Decodable {
            let text: String
            let expectedRoute: ChatModelRoute
            let approveCloud: Bool
            let cloudPreferenceRevision: Int?
            let selection: TurnSelection?
        }
        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        peer.state.chats[0].messages = []
        peer.state.tasks = []
        peer.state.settings.preference = "A private style choice PT83"
        peer.state.settings.preferenceRevision = 19
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try workspace.activateTestPeer(.init(state: peer.state, cursor: peer.cursor, progress: []), device: peer.device)
            workspace.files.stop()
            let chat = peer.chat.id
            let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            workspace.chatRoutesSeen[chat] = target.route
            if share {
                var selection = target.initialSelection(0)
                selection.approvePreference = true
                workspace.turnSelections[chat] = selection
            }
            let first = "Draft a short welcome for our guests."
            try #require(await workspace.send(first, in: chat, modelID: peer.model.id, approveCloud: true))
            let submission = try AppJSON.decoder().decode(Submission.self, from: #require(peer.initialBodies.first))
            #expect(submission.text == first && submission.approveCloud)
            #expect(submission.expectedRoute == target.route)
            #expect(submission.cloudPreferenceRevision == (share ? 19 : nil))
            #expect((submission.selection?.approvePreference == true) == share)
            if !share { #expect(submission.selection == nil) }

            let live = try #require(ChatFollowUpTarget(task: peer.task, chat: peer.chat, state: workspace.state,
                workspaceID: workspace.currentWorkspaceID, route: target.route))
            let text = "Mention our new garden HL32."
            #expect(await !workspace.sendFollowUp(text, to: live, mode: mode))
            #expect(peer.attempts.isEmpty)
            let session = try #require(ChatSession(workspace))
            let review = try #require(ChatFollowUpReview(target: live, mode: mode, text: text, session: session))
            try #require(await workspace.sendFollowUp(text, to: live, mode: mode, review: review))
            let addition = try #require(peer.attempts.first)
            #expect(addition.approveCloud && addition.expectedRoute == submission.expectedRoute)
            #expect(addition.cloudPreferenceRevision == 19)
            #expect(addition.mode == mode && addition.text == text)
            #expect(await !workspace.sendFollowUp(text, to: live, mode: mode, review: review))
            #expect(peer.initialBodies.count == 1 && peer.attempts.count == 1)
        }
    }
}
#endif
