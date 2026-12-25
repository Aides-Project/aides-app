import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct CenterSearchTests {
    private func searchField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.accessibilityIdentifier() == "component-center-search" {
            return field
        }
        for child in view.subviews {
            if let field = searchField(in: child) { return field }
        }
        return nil
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_COMPONENT_EVIDENCE"] != nil))
    func compositionAndSelectionInHiddenFieldEditor() async throws {
        _ = NSApplication.shared
        var edits = [String]()
        var submitted = 0
        var escaped = 0
        func search(_ text: String, request: Int) -> CenterSearchEditor {
            CenterSearchEditor(text: text, label: "Search components", placeholder: "Search",
                               request: request, change: { edits.append($0) },
                               submit: { submitted += 1 }, escape: { escaped += 1 })
        }
        let host = NSHostingView(rootView: search("", request: 0))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 32),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let field = try #require(searchField(in: host))
        #expect(field.accessibilityLabel() == "Search components")
        try #require(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        let insertion = NSRange(location: NSNotFound, length: 0)
        editor.setMarkedText("zhang", selectedRange: NSRange(location: 5, length: 0), replacementRange: insertion)
        #expect(editor.hasMarkedText() && edits.isEmpty)
        editor.insertText("账单", replacementRange: insertion)
        #expect(!editor.hasMarkedText() && edits == ["账单"])
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        host.rootView = search("账单", request: 1)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        #expect(editor.selectedRange() == NSRange(location: 0, length: 2))
        editor.insertText("合并 PDF", replacementRange: insertion)
        #expect(edits.last == "合并 PDF")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(submitted == 1 && escaped == 1)
        host.rootView = search("", request: 2)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        #expect(editor.string.isEmpty && field.stringValue.isEmpty)
        #expect(edits == ["账单", "合并 PDF"])
        #expect(!window.isVisible)
    }
}
