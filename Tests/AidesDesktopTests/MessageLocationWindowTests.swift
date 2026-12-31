#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

/// The only accessible UI and the only peer are in this test process.
@MainActor @Suite(.serialized)
struct MessageLocationWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_LOCATION_RENDER"] != nil))
    func explicitChoice() async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_LOCATION_RENDER"])
        try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: path))
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let defaults = UserDefaults.standard, key = UserDefaults.argumentDomain
        let original = defaults.volatileDomain(forName: key)
        defer { defaults.setVolatileDomain(original, forName: key) }
        for language in [AppLanguage.simplifiedChinese, .english] {
            var domain = original
            domain["aides.language"] = language.rawValue
            defaults.setVolatileDomain(domain, forName: key)
            let name = "synthetic.draft.host." + UUID().uuidString
            let settings = try #require(UserDefaults(suiteName: name))
            defer { settings.removePersistentDomain(forName: name) }
            let localization = DesktopLocalization(preferences: settings)
            localization.language = language
            try await DesktopLocalization.$shared.withValue(localization) {
                for recipient in MessageLocationTests.Recipient.allCases {
                    for here in [false, true] {
                        let zh = language == .simplifiedChinese
                        let name = (zh ? "zh-" : "en-") + recipient.rawValue + (here ? "-host" : "-paired")
                        try await exercise(recipient, here: here, zh: zh, file: folder.appendingPathComponent(name + ".png"))
                    }
                }
            }
        }
    }

    private func exercise(_ recipient: MessageLocationTests.Recipient, here: Bool, zh: Bool, file: URL) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        try recipient.select(on: peer)
        peer.state.chats[0].messages = []
        peer.state.tasks = []
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            let client = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:51439"),
                                          credential: .init(token: "synthetic", deviceID: peer.device))
            try workspace.activateLoopbackPeer(.init(state: peer.state, cursor: peer.cursor, progress: []),
                                                using: client, local: here)
            workspace.files.stop()
            let view = ChatTimelineFixture(workspace: workspace, chat: peer.chat, width: here ? 820 : 430,
                                           height: 720, dark: !here, type: .init(ui: here ? 14 : 17))
            defer { view.window.close() }
            let chat = peer.chat.id
            let route = try #require(ChatModelRoute(peer.model, in: workspace.state))
            let events = FollowUpInteractionTests()
            try await view.settle {
                view.find(ComposerTextView.self).count == 1 && workspace.chatRoutesSeen[chat] == route
            }
            let message = zh ? MessageLocationTests.Example.quoted.question : "Translate “only on this Mac” into Chinese."
            let editor = try await events.type(message, in: view)
            try await view.waitForElement {
                $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == true
            }
            try await view.waitForElement {
                $0.accessibilityIdentifier?() == "chat-model-button" && $0.isAccessibilityEnabled?() == true
            }
            // Traverse only this synthetic composer. The model selector
            // exposes an untruncated name and receiving host/service to AX.
            var modelControls = [String]()
            var selection: String?
            var checkboxes = 0
            _ = events.element(in: view.host) { node in
                if node.accessibilityRole?() == .checkBox { checkboxes += 1 }
                if let id = node.accessibilityIdentifier?(), id.hasPrefix("chat-model-") {
                    modelControls.append(id)
                    selection = (node.accessibilityValue?() as Any?) as? String
                }
                return false
            }
            #expect(modelControls == ["chat-model-button"] && checkboxes == 0)
            let value = try #require(selection)
            #expect(value.contains(peer.model.localPickerName) && value.contains(route.model))
            if !route.kind.isLocal { #expect(value.contains(workspace.state.billingLabel(for: peer.model))) }
            if route.kind.isLocal || !here { #expect(value.contains(ModelHost.label(workspace))) }
            #expect(peer.initialBodies.isEmpty && editor.string == message)
            try view.capture(to: file)
            if here { try await view.press("chat-send-draft") }
            else { try events.pressReturn(editor, flags: zh ? [] : .command) }
            try await view.settle { !workspace.isWorking && !peer.initialBodies.isEmpty }
            try #require(peer.initialBodies.count == 1 && peer.state.tasks.count == 1)
            let body = try AppJSON.decoder().decode(MessageLocationTests.Submission.self, from: peer.initialBodies[0])
            #expect(body.text.utf8.elementsEqual(message.utf8) && body.selection == nil)
            #expect(body.expectedRoute == route && body.modelID == peer.model.id && body.approveCloud == !route.kind.isLocal)
            #expect(peer.task.modelID == route.modelID && peer.attempts.isEmpty && peer.contextRequests == 0)
        }
    }
}

extension MessageLocationTests {
    /// Another window may have switched models while this editor still
    /// holds a draft with an unknown receipt. Retry may only check delivery.
    @Test(arguments: [Recipient.mlx, .api])
    func retainedEditorDoesNotRepostToNewModel(_ first: Recipient) async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        try first.select(on: peer)
        peer.state.tasks = []
        let chat = peer.chat.id
        peer.loseAcknowledgement = true
        peer.offlineReadback = true
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try peer.activateWindow(workspace)
            workspace.files.stop()
            let firstRoute = try #require(ChatModelRoute(peer.model, in: workspace.state))
            let view = ChatTimelineFixture(workspace: workspace, chat: peer.chat)
            defer { view.window.close() }
            let events = FollowUpInteractionTests()
            try await view.settle {
                view.find(ComposerTextView.self).count == 1 && workspace.chatRoutesSeen[chat] == firstRoute
            }
            let text = Example.quoted.question
            let editor = try await events.type(text, in: view)
            try events.pressReturn(editor)
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-submission-resolve" }
            let pending = try #require(workspace.pendingSubmission(in: chat))
            try #require(pending.receipt == nil && peer.readFailures > 0 && peer.initialSubmissions == [pending.request])
            let receipt = ChatSubmission.messageID(device: peer.device, chat: chat, request: pending.request)
            #expect(peer.chat.messages.last?.id == receipt && peer.task.modelID == firstRoute.modelID)
            #expect(editor.string == text)
            workspace.error = nil

            // Apply only the other picker's result, not the missing receipt.
            let method: CloudConnectionMethod = first == .mlx ? .openAIKey : .chatGPTSubscription
            let account = CloudPreviewData.save(method, to: &peer.state)
            try #require(peer.state.enableCloudConnection(account) == true)
            let other = try #require(peer.state.chatModels.first { $0.connectionID == account })
            let secondRoute = try #require(ChatModelRoute(other, in: peer.state))
            peer.state.chats[0].modelID = other.id
            peer.state.tasks[0].status = .completed
            peer.state.revision += 1
            workspace.state.models = peer.state.models
            workspace.state.cloudConnections = peer.state.cloudConnections
            workspace.state.chats[0].modelID = other.id
            workspace.chatRoutesSeen[chat] = secondRoute
            try await view.waitForElement {
                $0.accessibilityIdentifier?() == "chat-model-button" &&
                    (($0.accessibilityValue?() as Any?) as? String)?.contains(other.localPickerName) == true
            }
            try await view.waitForElement {
                $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == true
            }
            try #require(editor.string == text && peer.initialSubmissions == [pending.request])
            peer.offlineReadback = false
            try events.pressReturn(editor)
            try await view.settle { !workspace.isWorking && workspace.pendingSubmission(in: chat)?.receipt?.id == receipt }
            #expect(editor.string == text && peer.initialSubmissions == [pending.request] && peer.attempts.isEmpty)
            try await view.waitForElement {
                $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == false
            }
            try events.pressReturn(editor)
            try await view.settle()
            #expect(peer.initialBodies.count == 1 && peer.state.tasks.count == 1 && peer.task.modelID == firstRoute.modelID)
            try await view.press("chat-submission-resolve")
            try await view.settle { workspace.pendingSubmission(in: chat) == nil && editor.string.isEmpty }
            #expect(peer.initialSubmissions == [pending.request] && peer.attempts.isEmpty)
            let body = try AppJSON.decoder().decode(Submission.self, from: peer.initialBodies[0])
            #expect(body.text.utf8.elementsEqual(text.utf8) && body.expectedRoute == firstRoute)
        }
    }
}
#endif
