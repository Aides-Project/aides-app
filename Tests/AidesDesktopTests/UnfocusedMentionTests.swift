#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

extension FollowUpInteractionTests {
    /// Both a visible first result and an only match remain unselected until
    /// the user moves to an item. Return sends the literal draft in either case.
    @Test(arguments: ["@", "/"], ["", "Pro", "拼"])
    func unfocusedMentionSendsOriginal(_ symbol: String, suffix: String) async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        peer.state.tasks = []
        let kind: ContextKind = symbol == "@" ? .reference : .skill
        let first = TurnOption(UUID(), kind, "Proof 拼", "First", eligible: true)
        let second = TurnOption(UUID(), kind, "Agenda", "Second", eligible: true)
        peer.contextOptions = ContextOptions(revision: 15, items: [first, second])
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try peer.activateWindow(workspace)
            workspace.files.stop()
            let view = ChatTimelineFixture(workspace: workspace, chat: peer.chat)
            defer { view.window.close() }
            try await view.settle { view.find(ComposerTextView.self).count == 1 }
            let prefix = "原样 🌙  "
            let editor = try await type(prefix, in: view)
            let coordinator = try #require(editor.delegate as? ChatComposerInput.Coordinator)
            let sources = try #require(coordinator.input.sources)
            editor.setSelectedRange(NSRange(location: prefix.utf16.count, length: 0))
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: symbol == "@" ? [.shift] : [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: view.window.windowNumber, context: nil, characters: symbol,
                charactersIgnoringModifiers: symbol == "@" ? "2" : "/", isARepeat: false,
                keyCode: symbol == "@" ? 19 : 44))
            editor.keyDown(with: key)
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-mention-" + first.id.uuidString }
            try #require(sources.candidates == [first, second])
            try #require(sources.focusedID == nil && sources.confirmID == nil)

            if suffix == "拼" {
                // AppKit owns the first Return during composition. Use the
                // delegate directly without changing the system input source.
                let replace = NSRange(location: NSNotFound, length: 0)
                editor.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: replace)
                try #require(editor.hasMarkedText())
                let marked = editor.markedRange()
                let consumed = coordinator.textView(editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
                #expect(!consumed && editor.markedRange() == marked)
                #expect(editor.string == prefix + symbol + "pin")
                editor.insertText(suffix, replacementRange: replace)
                try #require(!editor.hasMarkedText())
            } else if !suffix.isEmpty {
                editor.insertText(suffix, replacementRange: editor.selectedRange())
                try await view.settle { sources.candidates == [first] }
            }
            let original = prefix + symbol + suffix
            try await view.settle { editor.string == original && coordinator.input.text == original }
            try #require(sources.focusedID == nil && sources.confirmID == nil)
            try #require(peer.initialBodies.isEmpty && peer.referencePreviews.isEmpty)
            try #require(view.window.attachedSheet == nil && workspace.turnSelections[peer.chat.id] == nil)

            try pressReturn(editor)
            try await view.settle { !workspace.isWorking && peer.initialBodies.count == 1 }
            let body = try #require(JSONSerialization.jsonObject(with: peer.initialBodies[0]) as? [String: Any])
            let sent = try #require(body["text"] as? String)
            #expect(sent.utf8.elementsEqual(original.utf8))
            #expect(body["selection"] == nil && workspace.turnSelections[peer.chat.id] == nil)
            #expect(peer.initialPaths == ["/api/v1/chats/" + peer.chat.id.uuidString + "/messages"])
            #expect(peer.referencePreviews.isEmpty && peer.attempts.isEmpty)
            #expect(view.window.attachedSheet == nil && sources.confirmID == nil && sources.mention == nil)
        }
    }
}
#endif
