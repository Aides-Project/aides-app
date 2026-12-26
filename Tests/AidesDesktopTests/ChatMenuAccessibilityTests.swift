#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

@MainActor
struct ChatMenuAccessibilityTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_NATIVE"] == "1"))
    func chatOptionsAnnouncesItsPurposeInBothLanguages() async throws {
        let workspace = Workspace(preview: true)
        var chat = Chat(title: "Sample", role: .task)
        chat.messages = [Message("Hello", role: .user)]
        workspace.state.chats = [chat]
        // AppKit may resolve native labels outside the Swift Testing task.
        // Use just the process's argument domain, never a persistent setting.
        let defaults = UserDefaults.standard
        let domain = UserDefaults.argumentDomain
        let original = defaults.volatileDomain(forName: domain)
        defer { defaults.setVolatileDomain(original, forName: domain) }
        for language in [AppLanguage.simplifiedChinese, .english] {
            var arguments = original
            arguments["aides.language"] = language.rawValue
            defaults.setVolatileDomain(arguments, forName: domain)
            let expected = language == .simplifiedChinese ? "对话选项" : "Chat options"
            let fixture = ChatTimelineFixture(workspace: workspace, chat: chat)
            defer { fixture.window.close() }
            try await fixture.waitForElement { item in
                item.accessibilityLabel?() == expected
            }
        }
    }
}
#endif
