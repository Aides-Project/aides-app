#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

extension FollowUpInteractionTests {
    @Test(arguments: [false, true], [ChatFollowUpMode.steer, .queue])
    func remoteModeRestriction(_ cloud: Bool, _ preference: ChatFollowUpMode) async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let peer = try FollowWindowPeer(cloud: cloud)
        defer { peer.close() }
        var payload = try #require(JSONSerialization.jsonObject(with: AppJSON.encoder().encode(peer.task)) as? [String: Any])
        payload["followUpModes"] = cloud ? [] : ["queue"]
        peer.state.tasks[0] = try AppJSON.decoder().decode(RunSummary.self, from: JSONSerialization.data(withJSONObject: payload))
        peer.publish()
        let suite = "AidesDesktopTests.remote-modes." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(preference.rawValue, forKey: ChatFollowUpMode.preferenceKey)
        let view = ChatTimelineFixture(workspace: peer.workspace, chat: peer.chat, windowPreferences: prefs)
        defer { view.window.close() }
        try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-follow-up-stop" }
        let field = try #require(view.find(ComposerTextView.self).first)
        try #require(view.window.makeFirstResponder(field))
        let draft = "Please use the earlier notes."
        field.insertText(draft, replacementRange: .init(location: 0, length: 0))
        try await view.settle { field.string == draft }
        @MainActor func submit(_ flags: NSEvent.ModifierFlags) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            if flags.contains(.command), view.window.performKeyEquivalent(with: event) { return }
            view.window.sendEvent(event)
        }
        try submit(preference == .steer ? [] : .command)
        try await view.settle()
        try #require(view.window.attachedSheet == nil)
        try #require(peer.attempts.isEmpty && field.string == draft)
        try submit(preference == .queue ? [] : .command)
        if cloud {
            try await view.settle()
            #expect(view.window.attachedSheet == nil && peer.attempts.isEmpty && field.string == draft)
        } else {
            try await view.settle { peer.attempts.count == 1 && field.string.isEmpty }
            #expect(peer.attempts.map(\.mode) == [.queue])
        }
        #expect(peer.cancellations.isEmpty)
    }
}
#endif
