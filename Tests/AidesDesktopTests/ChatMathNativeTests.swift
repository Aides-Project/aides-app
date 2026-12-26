import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatMathNativeTests {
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
    }
}
