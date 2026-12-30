#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension FollowUpInteractionTests {
    @Test func emptyDraftReviewRequiresMatchingCreation() throws {
        let workspace = Workspace(preview: true)
        var draft = Chat(title: "New", role: .task)
        let empty = draft
        draft.modelID = try #require(workspace.state.chatModels.first?.id)
        workspace.state.chats = []
        let initial = ChatReferenceLocation.firstMessage(created: nil)
        let retained = ChatReferenceLocation.firstMessage(created: draft.id)
        #expect(initial.matches(draft, in: workspace))
        #expect(!retained.matches(draft, in: workspace))
        workspace.state.chats = [empty]
        #expect(retained.matches(draft, in: workspace))
        #expect(!initial.matches(draft, in: workspace))
        #expect(!ChatReferenceLocation.transcript.matches(draft, in: workspace))
        #expect(!ChatReferenceLocation.firstMessage(created: UUID()).matches(draft, in: workspace))
        workspace.state.chats[0].areaID = UUID()
        #expect(!retained.matches(draft, in: workspace))
        workspace.state.chats = [Chat(title: "New", role: .task, projectID: UUID(), id: draft.id)]
        #expect(!retained.matches(draft, in: workspace))
        workspace.state.chats = [empty]
        workspace.state.chats[0].archivedAt = Date()
        #expect(!retained.matches(draft, in: workspace))
        workspace.state.chats = [draft]
        #expect(!retained.matches(draft, in: workspace))
        #expect(ChatReferenceLocation.transcript.matches(draft, in: workspace))
        workspace.state.chats = [empty]
        workspace.state.chats[0].messages = [Message("Already accepted", role: .user)]
        #expect(!retained.matches(draft, in: workspace))
    }

    /// A rejected first message leaves both a server-side empty chat and the
    /// original composer. Exercise the real binding between those two objects.
    @Test(arguments: ["@", "/"])
    func rejectedFirstMessageKeepsReferenceReview(_ symbol: String) async throws {
        struct Submission: Decodable {
            let text: String
            let requestID: UUID
            let modelID: UUID
            let expectedRoute: ChatModelRoute
            let approveCloud: Bool
            let selection: TurnSelection?
        }
        _ = NSApplication.shared
        let suite = "AidesDesktopTests.first-reference." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        peer.state.chats = []
        peer.state.tasks = []
        peer.acceptsChatCreation = true
        peer.initialRejection = 409
        let file = TurnOption(UUID(), .reference, "Agenda.txt", "Short", eligible: true, version: 3)
        let skill = TurnOption(UUID(), .skill, "Copy editing", "Short", eligible: true)
        let item = symbol == "@" ? file : skill
        peer.contextOptions = ContextOptions(revision: 17, items: [file, skill])
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try peer.activateWindow(workspace)
            workspace.files.stop()
            let route = try #require(ChatModelRoute(peer.model, in: workspace.state))
            let root = WorkspaceView(canvasWorkspace: workspace, updates: DesktopUpdates(), location: .home,
                                     page: .compose(.home), settings: nil, search: false)
            let host = NSHostingView(rootView: root.frame(width: 1060, height: 770)
                .desktopWindowStyle().defaultAppStorage(preferences))
            let window = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 1060, height: 770),
                                 styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            let app = AXUIElementCreateApplication(getpid())
            var windows: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
                NSApplication.shared.finishLaunching()
            }
            @MainActor func wait(_ ready: @MainActor () -> Bool, at location: Testing.SourceLocation = #_sourceLocation) async throws {
                for _ in 0..<80 {
                    try await Task.sleep(for: .milliseconds(50))
                    host.layoutSubtreeIfNeeded()
                    if ready() { return }
                }
                let reached = ready()
                try #require(reached, sourceLocation: location)
            }
            @MainActor func editor(_ node: NSView) -> ComposerTextView? {
                if let field = node as? ComposerTextView { return field }
                for child in node.subviews {
                    if let field = editor(child) { return field }
                }
                return nil
            }
            @MainActor func press(_ id: String, inSheet: Bool = false, at location: Testing.SourceLocation = #_sourceLocation) async throws {
                try await wait({
                    guard let owner = inSheet ? window.attachedSheet : window,
                          let content = owner.contentView else { return false }
                    if inSheet { owner.alphaValue = 0 }
                    content.layoutSubtreeIfNeeded()
                    _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                    _ = content.accessibilityHitTest(owner.convertPoint(toScreen: .init(x: 10, y: 10)))
                    return element(in: content) {
                        $0.accessibilityIdentifier?() == id && $0.isAccessibilityEnabled?() == true &&
                            $0.accessibilityPerformPress?() == true
                    }
                }, at: location)
            }

            try await press("chat-model-button")
            try await press("chat-model-" + peer.model.id.uuidString, inSheet: true)
            try await wait { window.attachedSheet == nil && editor(host) != nil &&
                workspace.chatRoutesSeen.values.contains(route) }
            let field = try #require(editor(host))
            let draft = "Check the wording ATLAS72 "
            field.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
            try await wait { field.string == draft }
            try #require(peer.chatCreations.isEmpty && peer.initialBodies.isEmpty)
            try pressReturn(field)
            try await wait { !workspace.isWorking && !peer.initialBodies.isEmpty }
            try #require(peer.chatCreations.count == 1 && peer.initialBodies.count == 1)
            let opening = try #require(JSONSerialization.jsonObject(with: peer.chatCreations[0]) as? [String: Any])
            let chat = try #require(workspace.state.chats.first)
            #expect(opening["id"] as? String == chat.id.uuidString)
            #expect(opening["modelID"] == nil && opening["text"] == nil)
            #expect(!String(decoding: peer.chatCreations[0], as: UTF8.self).contains("ATLAS72"))
            #expect(chat.messages.isEmpty && chat.modelID == nil && workspace.state.tasks.isEmpty)
            #expect(workspace.pendingSubmission(in: chat.id) == nil && workspace.chatRoutesSeen[chat.id] == route)
            let first = try AppJSON.decoder().decode(Submission.self, from: peer.initialBodies[0])
            #expect(first.text == draft.trimmed && first.selection == nil && first.approveCloud)
            #expect(first.modelID == peer.model.id && first.expectedRoute == route)
            // Inactive panels retain the error. If the picker made this the
            // active workspace, dismiss the actual refusal notice instead.
            try await wait { workspace.error != nil || window.attachedSheet != nil }
            if window.attachedSheet != nil {
                try await wait {
                    guard let notice = window.attachedSheet?.contentView else { return false }
                    notice.layoutSubtreeIfNeeded()
                    return element(in: notice) {
                        ($0.accessibilityLabel?() == L10n.text("OK") || $0.accessibilityTitle?() == L10n.text("OK")) &&
                            $0.accessibilityPerformPress?() == true
                    }
                }
                try await wait { window.attachedSheet == nil }
            } else {
                workspace.error = nil
            }
            peer.initialRejection = nil

            let retained = try #require(editor(host))
            try #require(retained.string == draft && window.makeFirstResponder(retained))
            retained.setSelectedRange(NSRange(location: retained.string.utf16.count, length: 0))
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: symbol == "@" ? [.shift] : [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: symbol,
                charactersIgnoringModifiers: symbol == "@" ? "2" : "/", isARepeat: false,
                keyCode: symbol == "@" ? 19 : 44))
            retained.keyDown(with: key)
            try await press("chat-mention-" + item.id.uuidString)
            try await wait { window.attachedSheet != nil && peer.referencePreviews == [item.id] }
            #expect(workspace.turnSelections[chat.id] == nil && retained.string == draft + symbol)
            try await press("chat-add-reference", inSheet: true)
            try await wait { window.attachedSheet == nil && retained.string == draft &&
                workspace.turnSelections[chat.id] != nil }
            let choice = try #require(workspace.turnSelections[chat.id])
            #expect(choice.approved == [item.id] && choice.modelID == peer.model.id)
            #expect(choice.documents == (symbol == "@" ? [file.id] : []))
            #expect(choice.skill == (symbol == "/" ? skill.id : nil))
            #expect(peer.referencePreviews == [item.id] && peer.chat.messages.isEmpty)
            try #require(peer.initialSubmissions == [first.requestID] && peer.chatCreations.count == 1)

            try await wait {
                element(in: host) {
                    $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == true
                }
            }
            if symbol == "@" { try await press("chat-send-draft") }
            else { try pressReturn(retained) }
            try await wait { !workspace.isWorking && (peer.initialBodies.count > 1 || workspace.error != nil || window.attachedSheet != nil) }
            #expect(workspace.error == nil)
            #expect(window.attachedSheet == nil)
            try #require(peer.initialBodies.count == 2)
            let second = try AppJSON.decoder().decode(Submission.self, from: peer.initialBodies[1])
            let path = "/api/v1/chats/" + chat.id.uuidString + "/messages"
            #expect(peer.chatCreations.count == 1 && peer.initialPaths == [path, path])
            #expect(second.requestID != first.requestID && second.text == first.text)
            #expect(second.modelID == first.modelID && second.expectedRoute == route && second.approveCloud)
            #expect(ChatReviewBaseline(choice).matches(second.selection))
            let receipt = ChatSubmission.messageID(device: peer.device, chat: chat.id, request: second.requestID)
            let delivered = try #require(workspace.state.chats.first)
            #expect(workspace.state.chats.count == 1 && delivered.id == chat.id && delivered.modelID == second.modelID)
            #expect(delivered.messages.map(\.id) == [receipt] && delivered.messages.first?.text == draft.trimmed)
            #expect(workspace.state.tasks.map(\.inputMessageID) == [receipt])
            #expect(workspace.pendingSubmission(in: chat.id) == nil && workspace.turnSelections[chat.id] == nil)
            #expect(peer.attempts.isEmpty)
        }
    }
}
#endif
