#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

extension FollowUpInteractionTests {
    enum RouteRestart: CaseIterable {
        case sameModel, upgradedLocal, upgradedCloud, downgraded, differentModel, renewedCredential

        var cloud: Bool { self == .upgradedCloud || self == .renewedCredential }
        var upgraded: Bool { self == .upgradedLocal || self == .upgradedCloud }
        var changedRoute: Bool { self == .differentModel || self == .renewedCredential }
    }

    /// Keep the original ChatView mounted through changes -> bootstrap. Only
    /// the view can register which route the user saw before the restart.
    @Test(arguments: RouteRestart.allCases)
    func expiredReferenceInRetainedWindow(_ change: RouteRestart) async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let peer = try FollowWindowPeer(cloud: change.cloud)
        defer { peer.close() }
        if !change.cloud {
            peer.model = ModelProfile(name: "Original MLX", kind: .mlx, endpoint: "", model: "original", downloadAvailable: true)
            peer.state.models = [peer.model]
            peer.state.chats[0].modelID = peer.model.id
        }
        peer.state.tasks = []
        peer.state.supportsLocalSolo = true
        peer.state.inputPolicyVersion = change.upgraded ? 2 : AppState.currentInputPolicy
        let item = TurnOption(UUID(), .reference, "Synthetic notes", "Preview", eligible: true)
        let options = ContextOptions(revision: 8, items: [item], supportsSelectedOnly: true)
        peer.contextOptions = options
        peer.waitForRestart = true

        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try peer.activateWindow(workspace)
            workspace.files.stop()
            let chat = peer.chat
            let before = try #require(ChatTurnTarget(workspace, chat: chat, model: peer.model))
            let connection = workspace.connectionRevision
            try #require(workspace.chatRoutesSeen[chat.id] == nil)
            var original = before.initialSelection(options.revision)
            original.documents = [item.id]
            original.approved = [item.id]
            original.selectedOnly = true
            try #require(before.accepts(original, in: options))
            workspace.turnSelections[chat.id] = original
            let view = ChatTimelineFixture(workspace: workspace, chat: chat)
            defer { view.window.close() }
            try await view.waitForElement {
                $0.accessibilityIdentifier?() == "chat-remove-reference-" + item.id.uuidString
            }
            let text = "Retain this draft. 请保留这段原话。"
            let editor = try await type(text, in: view)
            try await view.settle { peer.resumeChanges != nil && workspace.chatRoutesSeen[chat.id] == before.route }
            try #require(ChatReviewBaseline(original).matches(workspace.turnSelections[chat.id]))
            let resume = try #require(peer.resumeChanges)
            peer.waitForRestart = false
            peer.state.inputPolicyVersion = change == .downgraded ? 2 : AppState.currentInputPolicy
            if change == .differentModel {
                peer.model = ModelProfile(name: "Other MLX", kind: .mlx, endpoint: "", model: "other", downloadAvailable: true)
                peer.state.models.append(peer.model)
                peer.state.chats[0].modelID = peer.model.id
            } else if change == .renewedCredential {
                let i = try #require(peer.state.cloudConnections?.firstIndex { $0.id == before.route.connectionID })
                let revision = try #require(before.route.credentialRevision)
                peer.state.cloudConnections?[i].credentialRevision = revision + 1
            }
            peer.state.revision += 1
            let cursor = SyncCursor(workspaceID: peer.cursor.workspaceID, generation: UUID(), position: 0)
            peer.restart = SyncBootstrap(state: peer.state, cursor: cursor, progress: [])
            try resume()
            peer.resumeChanges = nil
            try await view.settle { workspace.connectionRevision > connection && peer.restart == nil }
            workspace.files.stop()
            let after = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            #expect(after.workspaceID == before.workspaceID && after.session.host == before.session.host)
            #expect(after.session.device == before.session.device && after.session != before.session)
            #expect((after.route != before.route) == change.changedRoute)
            try #require(workspace.turnSelections[chat.id] == nil && workspace.hasRetiredSources(in: chat.id))
            try await view.waitForElement {
                $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == false
            }
            try pressReturn(editor)
            try await view.settle()
            try #require(workspace.hasRetiredSources(in: chat.id) && editor.string == text)
            try await view.press("chat-clear-expired-references")
            try await view.settle { !workspace.hasRetiredSources(in: chat.id) && !workspace.isWorking }
            let maySend = !change.changedRoute && change != .downgraded
            try await view.waitForElement {
                $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == maySend
            }
            #expect(workspace.chatRoutesSeen[chat.id] == before.route)
            try #require(view.find(ComposerTextView.self).first === editor && editor.string.utf8.elementsEqual(text.utf8))
            try #require(peer.initialSubmissions.isEmpty && peer.initialBodies.isEmpty && peer.attempts.isEmpty)
            #expect(workspace.pendingSubmission(in: chat.id) == nil && workspace.turnSelections[chat.id] == nil)
            #expect(peer.state.tasks.isEmpty && peer.chat.messages == chat.messages)
            if !maySend {
                if change.changedRoute {
                    try await view.waitForElement {
                        $0.accessibilityIdentifier?() == "chat-model-button" && $0.isAccessibilityEnabled?() == true
                    }
                } else {
                    try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-input-policy" }
                }
                try pressReturn(editor)
                try await view.settle()
                #expect(editor.string == text && peer.initialPaths.isEmpty && peer.attempts.isEmpty)
                #expect(peer.state.tasks.isEmpty && workspace.pendingSubmission(in: chat.id) == nil)
                return
            }

            // A user action is still required. Neither clearing nor receiving
            // a fresh version stages a replacement source or retries a send.
            if change.cloud { try await view.press("chat-send-draft") }
            else { try pressReturn(editor) }
            try await view.settle { !workspace.isWorking && editor.string.isEmpty && !peer.initialBodies.isEmpty }
            struct Wire: Decodable {
                let requestID: UUID
                let modelID: UUID
                let expectedRoute: ChatModelRoute
                let inputPolicyVersion: Int
                let text: String
                let approveCloud: Bool
                let selection: TurnSelection?
            }
            try #require(peer.initialBodies.count == 1 && peer.state.tasks.count == 1)
            let body = try AppJSON.decoder().decode(Wire.self, from: peer.initialBodies[0])
            let action = change.cloud ? "messages" : "local-reply"
            #expect(peer.initialPaths == ["/api/v1/chats/\(chat.id.uuidString)/\(action)"])
            #expect(body.expectedRoute == before.route && body.modelID == before.route.modelID)
            #expect(body.inputPolicyVersion == AppState.currentInputPolicy && body.approveCloud == change.cloud)
            #expect(body.text.utf8.elementsEqual(text.utf8) && body.selection == nil)
            let receipt = ChatSubmission.messageID(device: peer.device, chat: chat.id, request: body.requestID)
            #expect(peer.initialSubmissions == [body.requestID] && peer.attempts.isEmpty)
            #expect(peer.task.modelID == body.modelID && peer.task.inputMessageID == receipt)
            #expect(workspace.state.chats.first?.messages.last?.id == receipt && peer.chat.messages.last?.text == text)
            #expect(workspace.pendingSubmission(in: chat.id) == nil)
        }
    }
}
#endif
