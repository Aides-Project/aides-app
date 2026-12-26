import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatAppearanceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_COMPOSER_RENDER"] != nil))
    func composerRecolorsExistingAndNewTextWithoutInterruptingComposition() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 350, height: 150),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let editor = ComposerTextView(usingTextLayoutManager: false)
        editor.isRichText = false
        window.contentView = editor
        try #require(window.makeFirstResponder(editor))
        let draft = "草稿 📖 English"
        let range = (draft as NSString).range(of: "📖")
        editor.string = draft
        editor.setSelectedRange(range)
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                let palette = theme.palette(dark: dark, increased: dark)
                editor.applyPalette(palette)
                #expect(editor.string == draft)
                #expect(editor.selectedRange() == range)
                #expect(window.firstResponder === editor)
                let existing = editor.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
                #expect(existing == NSColor(palette.text.color))
                #expect((editor.typingAttributes[.foregroundColor] as? NSColor) == NSColor(palette.text.color))
                #expect(editor.insertionPointColor == NSColor(palette.focus))
            }
        }
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: range)
        let marked = editor.markedRange()
        try #require(editor.hasMarkedText())
        let prior = editor.textColor
        let next = DesktopTheme.blueprint.palette(dark: false)
        editor.applyPalette(next)
        #expect(editor.hasMarkedText() && editor.markedRange() == marked)
        #expect(editor.textColor == prior)
        editor.insertText("中", replacementRange: marked)
        #expect(editor.string == "草稿 中 English")
        #expect(editor.textColor == NSColor(next.text.color))
    }
}
