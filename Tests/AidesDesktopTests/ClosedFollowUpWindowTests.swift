#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

extension FollowUpInteractionTests {
    /// A frozen grant can rule out both follow-up modes even before the
    /// first operation. The desktop sees only the empty list, not the grant.
    @Test(arguments: [WorkStatus.running, .waiting])
    func closedFollowUpsAllowStopAndExplicitNewMessage(_ status: WorkStatus) async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        peer.state.tasks[0].status = status
        peer.state.tasks[0].followUpModes = []
        let parent = peer.task.id
        let chat = peer.chat.id
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try peer.activateWindow(workspace)
            workspace.files.stop()
            let view = ChatTimelineFixture(workspace: workspace, chat: peer.chat)
            defer { view.window.close() }
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-follow-up-stop" }
            let draft = "Recheck the delivery date.\n保留原来的两项说明。"
            let editor = try await type(draft, in: view)
            try #require(workspace.state.tasks.first?.followUpModes == [])
            for id in ["chat-follow-up-send", "chat-follow-up-alternate", "chat-send-draft"] {
                #expect(!element(in: view.host) { $0.accessibilityIdentifier?() == id })
            }
            for flags in [NSEvent.ModifierFlags(), .command] {
                try pressReturn(editor, flags: flags)
                try await view.settle()
                try #require(view.window.attachedSheet == nil && editor.string == draft)
                try #require(peer.cancellations.isEmpty && peer.attempts.isEmpty && peer.initialSubmissions.isEmpty)
            }

            try await view.press("chat-follow-up-stop")
            try await view.settle { !workspace.isWorking && workspace.state.tasks.first?.status == .cancelled }
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-draft-retarget" }
            try #require(peer.cancellations == [parent] && peer.task.status == .cancelled)
            let retained = try #require(view.find(ComposerTextView.self).first)
            try #require(retained.string == draft)
            try pressReturn(retained)
            try await view.settle()
            try #require(peer.initialSubmissions.isEmpty && peer.attempts.isEmpty && retained.string == draft)

            // Choosing the destination and sending are two separate actions.
            try await view.press("chat-draft-retarget")
            try await view.waitForElement {
                $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == true
            }
            try #require(peer.initialSubmissions.isEmpty && peer.attempts.isEmpty && retained.string == draft)
            try await view.press("chat-send-draft")
            try await view.settle { !workspace.isWorking && peer.initialSubmissions.count == 1 && retained.string.isEmpty }
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-follow-up-stop" }
            #expect(peer.cancellations == [parent] && peer.attempts.isEmpty && peer.state.chatFollowUps.isEmpty)
            #expect(peer.initialPaths == ["/api/v1/chats/" + chat.uuidString + "/messages"])
            #expect(peer.state.tasks.map(\.status) == [.cancelled, .running])
            let request = try #require(peer.initialSubmissions.first)
            let message = ChatSubmission.messageID(device: peer.device, chat: chat, request: request)
            #expect(peer.chat.messages.map(\.id) == [peer.origin.id, message])
            #expect(peer.state.tasks.last?.inputMessageID == message && peer.state.tasks.last?.id != parent)
            let bytes = try #require(peer.initialBodies.first)
            let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let text = try #require(body["text"] as? String)
            #expect(text.utf8.elementsEqual(draft.utf8))
            #expect(body["selection"] == nil && body["operation"] == nil && body["agentToolProof"] == nil)
        }
    }
}
#endif
