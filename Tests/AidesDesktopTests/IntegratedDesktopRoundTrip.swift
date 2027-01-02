#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

// Requires the merged FollowUpInteractionTests and Home's WorkspaceView initializer.
// The peer intercepts requests in-process. Never use a saved workspace or a real host.
extension FollowUpInteractionTests {
    enum Crossing: Sendable { case queue, steer, name }

    @Test(arguments: [Crossing.queue, .steer, .name])
    func integratedDesktopRoundTrip(_ crossing: Crossing) async throws {
        _ = NSApplication.shared
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let workspace = peer.workspace
        try #require(workspace.isPreview && workspace.currentWorkspaceID == peer.cursor.workspaceID)
        if crossing == .name { peer.state.tasks = []; peer.publish() }
        let chat = peer.chat
        let aide = Chat.aide(name: "Atlas", modelID: peer.model.id, greeting: "Hi, I’m Atlas, your personal agent!")
        peer.state.supportsAide = true
        peer.state.chats.append(aide)
        peer.publish()
        workspace.home.preview(.init(workspaceID: peer.cursor.workspaceID, revision: 1))
        let suite = "AidesDesktopTests.crossing." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let mode: ChatFollowUpMode = crossing == .queue ? .queue : .steer
        prefs.set(mode.other.rawValue, forKey: ChatFollowUpMode.preferenceKey)
        let shell = NSPanel(contentRect: .init(x: 0, y: 0, width: 1080, height: 790),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        shell.isReleasedWhenClosed = false
        shell.alphaValue = 0
        shell.ignoresMouseEvents = true
        defer { shell.close() }
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        func wait(_ ready: () -> Bool, at site: Testing.SourceLocation = #_sourceLocation) async throws {
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(60))
                shell.contentView?.layoutSubtreeIfNeeded()
                _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                _ = shell.contentView?.accessibilityHitTest(shell.convertPoint(toScreen: .init(x: 20, y: 20)))
                if ready() { return }
            }
            Issue.record("Hidden desktop crossing timed out", sourceLocation: site)
            throw ServerError.invalidResponse
        }
        func first<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
            if let match = view as? T { return match }
            for child in view?.subviews ?? [] { if let match = first(type, in: child) { return match } }
            return nil
        }
        let settings = NSHostingView(rootView: ChatFollowUpSettings().padding().defaultAppStorage(prefs))
        shell.contentView = settings
        shell.orderBack(nil)
        try await wait { first(NSSegmentedControl.self, in: settings)?.segmentCount == 2 }
        let picker = try #require(first(NSSegmentedControl.self, in: settings))
        picker.selectedSegment = mode == .queue ? 0 : 1
        try #require(picker.sendAction(picker.action, to: picker.target))
        try await wait { prefs.string(forKey: ChatFollowUpMode.preferenceKey) == mode.rawValue }

        let page = WorkspaceView(canvasWorkspace: workspace, updates: DesktopUpdates(), location: .home,
                                 page: .chat(chat.id), settings: nil, search: false)
        let host = NSHostingView(rootView: page.frame(width: 1080, height: 790).desktopWindowStyle().defaultAppStorage(prefs))
        shell.contentView = host
        func editor() -> ComposerTextView? { first(ComposerTextView.self, in: host) }
        func shows(_ id: String) -> Bool { element(in: host) { $0.accessibilityIdentifier?() == id } }
        func labeled(_ title: String, press: Bool = false) -> Bool {
            element(in: host) { node in
                let words = [node.accessibilityLabel?(), node.accessibilityTitle?(),
                             (node.accessibilityValue?() as Any?) as? String].compactMap { $0 }
                return words.contains(title) && (!press || node.accessibilityPerformPress?() == true)
            }
        }
        try await wait { editor() != nil && workspace.chatRoutesSeen[chat.id] != nil }
        let draft = "Check the opening paragraph."
        let field = try #require(editor())
        try #require(shell.makeFirstResponder(field))
        field.insertText(draft, replacementRange: .init(location: 0, length: 0))
        try await wait { editor()?.string == draft }
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: peer.model))
        var choice = target.initialSelection(0)
        let badge = ChatTurnSources.referenceLabel(peer.origin)
        if crossing == .name {
            // Stage only a synthetic ticket. A preview catalog cannot grant its use.
            choice.preferredName = PreferredNameUse(workspace: peer.cursor.workspaceID, device: peer.device,
                                                     chat: chat.id, revision: 1, ticket: UUID())
            workspace.turnSelections[chat.id] = choice
            try await wait { workspace.nameDrafts.contains(chat.id) && workspace.turnSelections[chat.id]?.preferredName != nil }
        } else {
            try await wait { shows("chat-follow-up-send") && labeled(mode.sendLabel) && labeled(mode.alternateLabel) }
            choice.reference = peer.origin.id
            workspace.turnSelections[chat.id] = choice
            try await wait { labeled(badge) }
        }
        let range = NSRange(location: 6, length: 3)
        let current = try #require(editor())
        try #require(shell.makeFirstResponder(current))
        current.setSelectedRange(range)
        try await wait { element(in: host) { $0.accessibilityIdentifier?() == "workspace-home" && $0.accessibilityPerformPress?() == true } }
        // A disabled send button is not always present in the accessibility
        // tree. Verify the new editor and its actual draft binding instead.
        try await wait { editor()?.string == "" && editor() !== current }
        #expect(workspace.home.snapshot?.settings.enabled == true)
        #expect(!labeled(badge) && !shows("name-local-draft") && !shows("name-draft-reselect"))
        #expect(!shows("chat-follow-up-send") && !shows("chat-follow-up-stop"))
        let home = try #require(editor())
        try #require(shell.makeFirstResponder(home))
        home.insertText("Home only", replacementRange: .init(location: 0, length: 0))
        try await wait { editor()?.string == "Home only" && shell.firstResponder === home &&
            workspace.chatRoutesSeen[aide.id] != nil }
        #expect(shows("home-aide") && workspace.turnSelections[aide.id] == nil)
        #expect(!workspace.nameDrafts.contains(aide.id))
        try await wait { labeled(chat.title, press: true) }
        try await wait { editor()?.string == draft && editor()?.selectedRange() == range }
        let restored = try #require(editor())
        #expect(shell.firstResponder !== home)
        if crossing == .name {
            try await wait { shows("name-draft-reselect") }
            #expect(workspace.turnSelections[chat.id] == nil && workspace.nameDrafts.contains(chat.id))
        } else {
            try await wait { labeled(badge) }
            #expect(workspace.turnSelections[chat.id]?.reference == peer.origin.id)
        }
        try pressReturn(restored)
        try await Task.sleep(for: .milliseconds(180))
        #expect(peer.attempts.isEmpty && peer.initialPaths.isEmpty && restored.string == draft)
        func checkAideDraft() async throws {
            try await wait { element(in: host) { $0.accessibilityIdentifier?() == "home-aide" && $0.accessibilityPerformPress?() == true } }
            try await wait { editor()?.string == "Home only" }
            #expect(!shows("chat-follow-up-send") && !labeled(badge))
            #expect(workspace.state.aideChat?.messages.count == 1 && peer.initialPaths.isEmpty)
        }
        if crossing == .name { return try await checkAideDraft() }
        workspace.clearSources(in: chat.id)
        try await wait { !labeled(badge) && labeled(mode.sendLabel) && editor()?.string == draft }
        try pressReturn(try #require(editor()))
        try await wait { peer.attempts.count == 1 && peer.state.chatFollowUps.count == 1 && editor()?.string == "" }
        let request = try #require(peer.attempts.first)
        #expect(request.mode == mode && request.taskID == peer.task.id && request.chatID == chat.id)
        #expect(request.text == draft && request.originMessageID == peer.origin.id && request.attemptID == peer.task.followUpAttemptID)
        #expect(peer.state.chatFollowUps.first?.status == (mode == .queue ? .queued : .received))
        #expect(peer.cancellations.isEmpty && peer.initialPaths.isEmpty)
        try await checkAideDraft()
        #expect(!shell.isKeyWindow && !shell.isMainWindow)
    }
}
#endif
