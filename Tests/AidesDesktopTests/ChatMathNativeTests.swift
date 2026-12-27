import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatMathNativeTests {
    private func restored(_ source: String) throws -> AttributedString {
        let markdown = ChatMathMarkdown(source)
        return markdown.restore(try AttributedString(markdown: markdown.markdown))
    }

    @Test func scannerPreservesIncompleteFormulasAndLinkDestinations() throws {
        let unfinished = #"\(x_i^2 \|\vec{v}\| unfinished $y$"#
        let text = try restored(unfinished)
        #expect(String(text.characters) == unfinished)
        let spans = text.runs.filter { $0[ChatMathSpan.self] != nil }
        #expect(spans.map { String(text[$0.range].characters) } == ["$y$"])
        let relative = try restored("[relative][id]\n\n[id]: /a/$x$/b")
        #expect(relative.runs.first?.link?.relativeString == "/a/$x$/b")
        let link = try restored(#"[read](https://example.com/items/$id$) $x$"#)
        #expect(link.runs.first?.link?.absoluteString == "https://example.com/items/$id$")
        #expect(link.runs.filter { $0[ChatMathSpan.self] != nil }.count == 1)
    }

    @Test func promotionAndWholeExpressionFallback() throws {
        let metrics = ChatReadingMetrics(bodySize: 16)
        let raw = #"$\vec{v} + \bar{x}$"#
        let value = try restored(raw)
        let wide = ChatMathText.pieces(value, metrics: metrics, width: 320)
        let narrow = ChatMathText.pieces(value, metrics: metrics, width: 12)
        guard case .paragraph(_, let inline) = wide.first,
              case .display(let promoted, let expression?) = narrow.first else {
            Issue.record("Expected an inline attachment and a narrow-column display")
            return
        }
        #expect(promoted == raw)
        #expect(inline.count == 1)
        #expect(expression.layout.width > 12)
        let invalid = #"$x + \input{secret}$"#
        let unsupported = ChatMathText.pieces(try restored(invalid), metrics: metrics, width: 320)
        guard case .paragraph(let body, let attachments) = unsupported.first else {
            Issue.record("Unsupported inline math must stay readable")
            return
        }
        #expect(String(body.characters) == invalid && attachments.isEmpty)
        for source in [#"$$x + \unknown{y}$$"#, "$$" + String(repeating: "a", count: 4097) + #"\|x\|$$"#] {
            let display = try restored(source)
            #expect(ChatMathText.startsWithDisplay(display) && ChatMathText.endsWithDisplay(display))
            guard case .display(let unabridged, nil) = ChatMathText.pieces(display, metrics: metrics, width: 500).first else {
                Issue.record("Unsupported display math needs a whole-formula fallback")
                continue
            }
            #expect(unabridged == source)
        }
    }

    @Test func nativeBoxesAndBounds() throws {
        let equation = try #require(ChatLaTeX(#"\begin{aligned}a&=\frac{1}{2}\\b&=\int_0^1x^2\,dx\end{aligned}"#))
        let box = try #require(ChatMathLayout(equation, size: 18, display: true))
        #expect(box.ascent > 18 && box.descent > 18 && box.width > 36)
        #expect(ChatMathLayout(equation, size: .infinity, display: true) == nil)
        let long = try #require(ChatLaTeX(String(repeating: "a+", count: 300) + "b"))
        let wide = try #require(ChatMathLayout(long, size: 22, display: true))
        #expect(wide.width > 360)
        let huge = try #require(ChatLaTeX(String(repeating: "W", count: 768)))
        #expect(ChatMathLayout(huge, size: 64, display: true) == nil)
    }

    @Test func attachmentSelectionRestoresOnlySelectedSource() throws {
        let formula = #"\(\frac{1}{2}\)"#
        let node = try #require(ChatLaTeX(formula))
        let box = try #require(ChatMathLayout(node, size: 18, display: false))
        let raw = "😀 公式 " + formula + formula + " rest"
        let text = NSMutableAttributedString(string: raw)
        for _ in 0..<2 {
            ChatMathSelection.install(box, at: (text.string as NSString).range(of: formula), in: text,
                                      color: .labelColor, alternative: node.alternative)
        }
        let first = (text.string as NSString).range(of: "\u{fffc}")
        #expect(ChatMathSelection.expanded(text, first) == formula)
        #expect(ChatMathSelection.expanded(text, NSRange(location: 0, length: text.length)) == raw)
        #expect(ChatMathSelection.expanded(text, NSRange(location: 0, length: 2)) == nil)
        #expect(ChatMathSelection.expanded(text, NSRange(location: 1, length: text.length - 1)) == nil)
        #expect(ChatMathSelection.expanded(text, NSRange(location: NSNotFound, length: 1)) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SELECTION_NATIVE"] == "1"))
    func nativeMarkdownSelectionAndCodeStayDistinct() async throws {
        _ = NSApplication.shared
        let source = #"Cost $5.00. **Result** $x_i^2$. Code `$raw$`."#
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: ChatMarkdownView(source: source)
            .environment(\.desktopTypography, DesktopTypography(content: 24)).frame(width: 300))
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        view.layoutSubtreeIfNeeded()
        func find(_ node: NSView) -> SelectionTextView? {
            if let field = node as? SelectionTextView, field.hasMath { return field }
            for child in node.subviews {
                if let field = find(child) { return field }
            }
            return nil
        }
        let field = try #require(find(view))
        #expect(field.string == "Cost $5.00. Result \u{fffc}. Code $raw$.")
        field.setSelectedRange((field.string as NSString).range(of: "\u{fffc}"))
        #expect(SelectionMenu.excerpt(field)?.text == "$x_i^2$")
        let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try #require(field.menu(for: event))
        #expect(menu.items.first?.identifier?.rawValue == "aides.selection.latex")
        let copy = try #require(menu.items.first as? SelectionMenuItem)
        let pasteboardChange = NSPasteboard.general.changeCount
        field.canCopy = { false }
        copy.performSelection()
        #expect(NSPasteboard.general.changeCount == pasteboardChange)
        #expect(field.menu(for: event) == nil)
    }
}
