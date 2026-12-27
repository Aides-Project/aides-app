import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatMarkdownLongRowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SELECTION_NATIVE"] == "1"))
    func longAnswerSelectsAcrossRowsAndReturnsFromDistantNote() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 520, height: 320),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let body = (1...384).map { "Reading \($0) · 阅读记录 **280** minutes." }.joined(separator: "\n\n")
        let answer = "First[^a]\n\nSecond[^a]\n\n" + body + "\n\n[^a]: End of report"
        let message = UUID()
        let context = SelectionContext(workspace: Workspace(preview: true), workspaceID: nil, client: nil,
                                       ask: nil, active: { true })
        var jumps: [Int] = []
        let view = NSHostingView(rootView: ScrollViewReader { proxy in
            ScrollView {
                ChatMarkdownView(source: answer)
                    .chatSelectionGroup(message)
                    .environment(\.selectionContext, context)
                    .environment(\.chatMarkdownJump, { location in
                        jumps.append(location.section)
                        proxy.scrollTo(location, anchor: .center)
                    })
            }
        })
        window.contentView = view

        func fields(_ node: NSView) -> [SelectionTextView] {
            if let field = node as? SelectionTextView { return [field] }
            return node.subviews.flatMap { fields($0) }
        }
        func visible(_ text: String) async throws -> SelectionTextView {
            for _ in 0..<80 {
                view.layoutSubtreeIfNeeded()
                let mounted = fields(view)
                if let field = mounted.first(where: { $0.string == text && !$0.visibleRect.isEmpty }) {
                    // SwiftUI may prefetch more than one screen. The entire
                    // 387-row document must never require 387 NSTextViews.
                    #expect(mounted.count < 387)
                    return field
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            let found = fields(view).first { $0.string == text && !$0.visibleRect.isEmpty }
            return try #require(found, "Missing visible paragraph: \(text)")
        }
        func followNote(in field: SelectionTextView) throws {
            let offset = (field.string as NSString).range(of: "[^a]").location
            let url = try #require(field.textStorage?.attribute(.link, at: offset, effectiveRange: nil) as? URL)
            field.clicked(onLink: url, at: offset)
        }

        let second = try await visible("Second[^a]")
        let third = try await visible("Reading 1 · 阅读记录 280 minutes.")
        let group = try #require(second.paragraphs)
        let prefix = "Reading 1 · 阅读记录 280"
        group.select(from: second, offset: 1, through: third, end: prefix.utf16.count)
        #expect(group.text(in: window) == "econd[^a]\n\n" + prefix)
        group.clear()
        try followNote(in: second)
        let note = try await visible("[^a]: End of report")
        try followNote(in: note)
        _ = try await visible("Second[^a]")
        #expect(jumps == [386, 1])
    }
}
