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
        _ = NSApplication.shared
        func height(_ source: String, _ type: DesktopTypography, streaming: Bool) -> CGFloat {
            let content = ChatMarkdownView(source: source, streaming: streaming)
                .environment(\.desktopTypography, type)
                .frame(width: 320)
            // ImageRenderer cannot measure or draw native TextKit views.
            return NSHostingView(rootView: content.fixedSize(horizontal: false, vertical: true)).fittingSize.height
        }

        for streaming in [false, true] {
            let baseline = DesktopTypography()
            let code = DesktopTypography(code: 26)
            let content = DesktopTypography(content: 28)
            for source in ["Sample", "# Heading", "- List", "`sample`", "| Value |\n| --- |\n| `sample` |"] {
                let original = height(source, baseline, streaming: streaming)
                let larger = height(source, content, streaming: streaming)
                let unchanged = height(source, code, streaming: streaming)
                #expect(larger > original)
                #expect(unchanged == original)
            }
            let fence = "```\nlet x = 1\n```"
            let original = height(fence, baseline, streaming: streaming)
            #expect(height(fence, code, streaming: streaming) > original)
            #expect(height(fence, content, streaming: streaming) == original)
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

extension DesktopTypographyTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SELECTION_NATIVE"] == "1"))
    func nativeMarkdownHeadingsListsAndFootnoteReturn() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 340, height: 670),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let sample = """
        # One
        ## Two
        ### Three
        #### Four
        ##### Five
        ###### Six

        99. 前一项[^a]
        100. 后一项[^a]

        [^a]: Explanation
        """
        var visited: [ChatMarkdownLocation] = []
        let view = NSHostingView(rootView: ChatMarkdownView(source: sample)
            .environment(\.desktopTypography, DesktopTypography(content: 16))
            .environment(\.chatMarkdownJump, { visited.append($0) })
            .frame(width: 320))
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        view.layoutSubtreeIfNeeded()

        let all = fields(view)
        for (title, size) in zip(["One", "Two", "Three", "Four", "Five", "Six"], [20, 18, 17, 16, 16, 15]) {
            let field = try #require(all.first { $0.string == title })
            let font = try #require(field.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
            #expect(font.pointSize == CGFloat(size))
        }
        let first = try #require(all.first { $0.string == "前一项[^a]" })
        let second = try #require(all.first { $0.string == "后一项[^a]" })
        let note = try #require(all.first { $0.string == "[^a]: Explanation" })
        let left = first.convert(first.bounds, to: view).minX
        let next = second.convert(second.bounds, to: view).minX
        #expect(abs(left - next) <= 1)
        for field in [second, note] {
            let offset = (field.string as NSString).range(of: "[^a]").location
            let target = try #require(field.textStorage?.attribute(.link, at: offset, effectiveRange: nil) as? URL)
            field.clicked(onLink: target, at: offset)
            await Task.yield()
            view.layoutSubtreeIfNeeded()
        }
        #expect(visited.map(\.section) == [8, 7])
        #expect(visited.first?.document == visited.last?.document)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SELECTION_NATIVE"] == "1"),
          arguments: [15, 65])
    func footnotesScrollToAndFromUnmountedSections(rows: Int) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 350, height: 280),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let sample = "Front[^a]\n\nSecond[^a]\n\n" + (0..<rows).map { "line \($0)\n\n" }.joined() + "[^a]: Note"
        var visited: [Int] = []
        let view = NSHostingView(rootView: ScrollViewReader { scroll in
            ScrollView {
                ChatMarkdownView(source: sample)
                    .environment(\.chatMarkdownJump, { location in
                        visited.append(location.section)
                        scroll.scrollTo(location, anchor: .center)
                    })
            }
        })
        window.contentView = view
        for text in ["Second[^a]", "[^a]: Note", "Second[^a]"] {
            var visible: SelectionTextView?
            for _ in 0..<30 {
                view.layoutSubtreeIfNeeded()
                visible = fields(view).first {
                    $0.string == text && view.bounds.intersects($0.convert($0.bounds, to: view))
                }
                if visible != nil { break }
                try await Task.sleep(for: .milliseconds(32))
            }
            let field = try #require(visible)
            if visited.count == 2 { break }
            let offset = (field.string as NSString).range(of: "[^a]").location
            let target = try #require(field.textStorage?.attribute(.link, at: offset, effectiveRange: nil) as? URL)
            field.clicked(onLink: target, at: offset)
            try await Task.sleep(for: .milliseconds(60))
        }
        #expect(visited == [rows + 2, 1])
    }

    private func fields(_ node: NSView) -> [SelectionTextView] {
        if let text = node as? SelectionTextView { return [text] }
        return node.subviews.flatMap { fields($0) }
    }
}
