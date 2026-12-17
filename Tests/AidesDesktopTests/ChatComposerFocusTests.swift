import AppKit
import Testing
@testable import AidesDesktop

@MainActor
struct ChatComposerFocusTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_COMPOSER_RENDER"] != nil))
    func disabledEditorCannotRegainFocusUnderAnOverlay() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let editor = ComposerTextView(usingTextLayoutManager: false)
        let focus = ChatComposerFocus()
        focus.field = editor
        editor.string = "Hello Aides"
        window.contentView = editor
        #expect(window.makeFirstResponder(editor))
        let selected = NSRange(location: 2, length: 4)
        editor.setSelectedRange(selected)
        editor.setInputEnabled(false, focus: focus)
        #expect(!editor.acceptsFirstResponder && !editor.canBecomeKeyView)
        #expect(!editor.isEditable && !editor.isSelectable)
        #expect(window.firstResponder !== editor)
        focus.restore()
        #expect(window.firstResponder !== editor)
        editor.setInputEnabled(true, focus: focus)
        #expect(editor.isEditable && editor.isSelectable)
        #expect(window.firstResponder === editor)
        #expect(editor.selectedRange() == selected)
        #expect(editor.string == "Hello Aides")
    }
}
