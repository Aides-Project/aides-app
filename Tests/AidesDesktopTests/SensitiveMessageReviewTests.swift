#if DEBUG
import AppKit
import Testing
@testable import AidesDesktop

@MainActor
struct SensitiveMessageReviewTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func nativeReviewShowsExactMessageAndDefaultsToCancel() throws {
        _ = NSApplication.shared
        let name = "aides.tests.review." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: name))
        defer { preferences.removePersistentDomain(forName: name) }
        try DesktopLocalization.$shared.withValue(DesktopLocalization(preferences: preferences)) {
            let text = String(repeating: "病历 · test note\n", count: 80) + "Final line"
            for language in [AppLanguage.english, .simplifiedChinese] {
                DesktopLocalization.shared.language = language
                let panel = try SensitiveMessageReview.panel(text: text, provider: "Provider", model: "Model",
                                                             type: DesktopTypography(content: 28))
                #expect(panel.informativeText.hasPrefix("Provider\nModel\n"))
                #expect(panel.buttons.first?.keyEquivalent == "\r")
                #expect(panel.buttons.first?.title == L10n.text("Cancel"))
                #expect(panel.buttons.last?.title == (language == .english ? "Send Once" : "仅发送这一次"))
                let preview = try #require((panel.accessoryView as? NSScrollView)?.documentView as? NSTextView)
                #expect(!preview.isEditable && preview.string == text)
                #expect(preview.font?.pointSize == 28)
                #expect(!panel.window.isVisible)
            }
        }
    }
}
#endif
