import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct DesktopTypographyTests {
    @Test func independentSizesKeepTheirRangesAndExistingPreferences() {
        #expect(DesktopTypography.uiKey == "aides.fontSize.interface")
        #expect(DesktopTypography.codeKey == "aides.fontSize.code")
        #expect(DesktopTypography.contentKey == "aides.fontSize.reply")
        #expect(DesktopTypography() == DesktopTypography(ui: 13, code: 13, content: 16))
        #expect(DesktopTypography(ui: 0, code: 0, content: 0) == DesktopTypography(ui: 11, code: 10, content: 11))
        #expect(DesktopTypography(ui: 99, code: 99, content: 99) == DesktopTypography(ui: 20, code: 26, content: 28))
        for (ui, expected) in [(11, 11), (13, 12), (15, 14), (20, 18)] {
            for type in [DesktopTypography(ui: ui), DesktopTypography(ui: ui, code: 26),
                         DesktopTypography(ui: ui, content: 28)] {
                #expect(type.pointSize(for: .body) == CGFloat(ui))
                #expect(type.pointSize(for: .sidebar) == CGFloat(expected))
                #expect(type.pointSize(for: .sidebarGroup) == CGFloat(expected - 1))
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_COMPOSER_RENDER"] != nil))
    func cachedAndStreamingMarkdownRespondToTheRelevantSize() throws {
        func height(_ source: String, _ type: DesktopTypography, streaming: Bool) throws -> Int {
            let content = ChatMarkdownView(source: source, streaming: streaming)
                .environment(\.desktopTypography, type)
                .frame(width: 320)
            return try #require(ImageRenderer(content: content).cgImage).height
        }

        for streaming in [false, true] {
            let baseline = DesktopTypography()
            let code = DesktopTypography(code: 26)
            let content = DesktopTypography(content: 28)
            for source in ["Sample", "# Heading", "- List"] {
                let original = try height(source, baseline, streaming: streaming)
                let larger = try height(source, content, streaming: streaming)
                let unchanged = try height(source, code, streaming: streaming)
                #expect(larger > original)
                #expect(unchanged == original)
            }
            for source in ["`sample`", "```\nlet x = 1\n```", "| Value |\n| --- |\n| `sample` |"] {
                let original = try height(source, baseline, streaming: streaming)
                let larger = try height(source, code, streaming: streaming)
                #expect(larger > original)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_COMPOSER_RENDER"] != nil))
    func nativeEditorUpdatesExistingTextAndTypingWithoutReplacingDraftOrMarkedText() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 350, height: 150),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let editor = ComposerTextView(usingTextLayoutManager: false)
        editor.isRichText = false
        window.contentView = editor
        #expect(window.makeFirstResponder(editor))
        editor.string = "Aides 草稿"
        let range = NSRange(location: 2, length: 2)
        editor.setSelectedRange(range)
        for size in [CGFloat(11), 28, 16] {
            editor.applyFontSize(size)
            #expect(editor.string == "Aides 草稿")
            #expect(editor.selectedRange() == range)
            #expect(window.firstResponder === editor)
            let existing = editor.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            #expect(existing?.pointSize == size)
            #expect((editor.typingAttributes[.font] as? NSFont)?.pointSize == size)
        }
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: range)
        let composing = editor.markedRange()
        #expect(editor.hasMarkedText())
        editor.applyFontSize(28)
        #expect(editor.hasMarkedText())
        #expect(editor.markedRange() == composing)
        editor.insertText("中", replacementRange: composing)
        editor.insertText("文", replacementRange: editor.selectedRange())
        #expect(editor.string == "Ai中文s 草稿")
        #expect(!editor.hasMarkedText())
        let typed = editor.textStorage?.attribute(.font, at: 3, effectiveRange: nil) as? NSFont
        #expect(typed?.pointSize == 28)
        #expect(editor.font?.pointSize == 28)
    }
}
