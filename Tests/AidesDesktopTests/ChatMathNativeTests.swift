import AidesCore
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

    @Test func inlineChineseTaskTableAndFootnoteKeepTheirOwnMarkers() throws {
        let raw = #"记 $x_i$、$\bar{x}$、$\vec{v}$ 和 $\vec{v}$。"#
        let document = ChatMarkdownDocument("""
        \(raw)

        - [x] \(raw)

        | 量 |
        | --- |
        | \(raw) |

        参见[^a]。

        [^a]: \(raw)
        """)
        var task = false
        var cell = false
        var count = 0
        func check(_ value: AttributedString) {
            let runs = value.runs.filter { $0[ChatMathSpan.self] != nil }
            guard !runs.isEmpty else { return }
            count += 1
            #expect(runs.map { String(value[$0.range].characters) } == ["$x_i$", #"$\bar{x}$"#, #"$\vec{v}$"#, #"$\vec{v}$"#])
            #expect(Set(runs.compactMap { $0[ChatMathSpan.self]?.number }).count == 4)
        }
        for section in document.sections {
            switch section {
            case .block(let block):
                if block.checked == true { task = true }
                check(block.text)
            case .table(let table):
                for row in table.rows where !row.isHeader {
                    if let value = row.cells[0] { cell = true; check(value) }
                }
            }
        }
        #expect(task && cell && count == 4)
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

#if DEBUG
extension ChatMathNativeTests {
    @Test func switchingLanguageChangesOnlyTheFormulaDescription() throws {
        let suite = "test.math." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: preferences)
        let raw = #"$\bar{x}$"#
        let metrics = ChatReadingMetrics(bodySize: 16)
        try DesktopLocalization.$shared.withValue(local) {
            let cases: [(AppLanguage, String)] = [(.english, "mean of x"), (.simplifiedChinese, "x 的均值")]
            for (language, expected) in cases {
                local.language = language
                let formula = try #require(ChatInlineFormula(raw, metrics: metrics, display: false))
                let storage = NSMutableAttributedString(string: raw)
                ChatMathSelection.install(formula.layout, at: NSRange(location: 0, length: storage.length),
                                          in: storage, color: .labelColor, alternative: formula.alternative)
                let attachment = try #require(storage.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)
                #expect(attachment.image?.accessibilityDescription == expected)
                #expect(ChatMathSelection.expanded(storage, NSRange(location: 0, length: 1)) == raw)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SELECTION_NATIVE"] == "1"))
    func nativeDisplayPairsAndSourceRecovery() async throws {
        _ = NSApplication.shared
        let suite = "test.math." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: preferences)
        try await DesktopLocalization.$shared.withValue(local) {
            for narrow in [false, true] {
                local.language = narrow ? .english : .simplifiedChinese
                try await displayPairs(narrow: narrow)
            }
        }
    }

    private func displayPairs(narrow: Bool) async throws {
        let samples = [
            #"\bar{x} = \frac{1}{7}\,\sum_{i=1}^{7} x_i = \frac{280}{7} = 40"#,
            #"\sigma = \sqrt{\frac{1}{7}\,\sum\limits_{i=1}^{7}(x_i-\bar{x})^2} \approx 15.12"#,
            #"\hat{v} = \frac{\vec{v}}{\lVert\vec{v}\rVert}"#,
            #"\int_0^1 x^2\,\mathrm{d}x = \frac{1}{3}"#,
            #"\lim_{x\to 0}\frac{\sin x}{x}=1"#,
            #"I_2 = \begin{pmatrix}1&0\\0&1\end{pmatrix}"#,
            #"|x| = \begin{cases}x,&x\ge 0\\-x,&x<0\end{cases}"#,
            #"\overline{x} = \frac{\displaystyle\sum\limits_{i=1}^{7}x_i}{7}"#
        ]
        let blocks = samples.enumerated().map { index, text in
            MessageBlock(id: "math-\(index)", kind: "math", fallback: text, text: text)
        }
        let workspace = Workspace(preview: true)
        let message = Message("Math", role: .assistant, presentation: .init(blocks: blocks))
        try #require(message.presentation?.blocks == blocks)
        var chat = Chat(title: "Math", role: .task)
        chat.messages = [message]
        workspace.state.chats = [chat]
        let contexts = blocks.map { block in
            ChatBlockContext(workspace: workspace, chat: chat, message: message, block: block,
                             scope: .init(workspace, chat, message, block), lifetime: ChatBlockLifetime())
        }
        let column: CGFloat = narrow ? 240 : 464
        let size = DesktopTypography(content: narrow ? 24 : 16)
        let root = VStack(spacing: size.contentSize) {
            ForEach(samples.indices, id: \.self) { index in
                HStack(spacing: 24) {
                    ChatMarkdownView(source: "$$" + samples[index] + "$$").frame(width: column)
                    ChatBlockRenderer(context: contexts[index]).frame(width: column)
                }
            }
        }
        .padding(12)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.desktopTypography, size)
        .environment(\.locale, L10n.locale)
        .environment(\.colorScheme, narrow ? .dark : .light)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: narrow ? .darkAqua : .aqua)
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()

        if let path = ProcessInfo.processInfo.environment["AIDES_MATH_PREVIEWS"] {
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            let name = narrow ? "math-dark-en-240-24.png" : "math-light-zh-464-16.png"
            try png.write(to: URL(fileURLWithPath: path).appending(path: name), options: .withoutOverwriting)
        }

        func fields(_ view: NSView) -> [SelectionTextView] {
            if let field = view as? SelectionTextView, field.hasMath { return [field] }
            return view.subviews.flatMap { fields($0) }
        }
        var recovered = Set<String>()
        var scrollCount = 0
        for field in fields(host) {
            let storage = try #require(field.textStorage)
            try #require(storage.string == "\u{fffc}")
            let attachment = try #require(storage.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)
            field.setSelectedRange(NSRange(location: 0, length: 1))
            let source = try #require(SelectionMenu.excerpt(field)?.text)
            let latex = try #require(ChatLaTeX(source))
            #expect(attachment.image?.accessibilityDescription == latex.spoken(language: narrow ? .english : .simplifiedChinese))
            recovered.insert(source)
            let rect = field.convert(field.bounds, to: host)
            let start: CGFloat = source.hasPrefix("$$") ? 12 : 36 + column
            #expect(rect.height >= attachment.bounds.height)
            if attachment.bounds.width > column {
                scrollCount += 1
                let scroll = try #require(field.enclosingScrollView)
                #expect(abs(rect.minX - start) <= 1)
                let clip = scroll.contentView
                let end = try #require(scroll.documentView).bounds.width - clip.bounds.width
                #expect(end > 0)
                clip.scroll(to: .init(x: end, y: 0))
                #expect(abs(clip.bounds.minX - end) <= 1)
                #expect(SelectionMenu.excerpt(field)?.text == source)
            } else {
                #expect(abs(rect.midX - (start + column / 2)) <= 1)
            }
        }
        #expect(recovered == Set(samples + samples.map { "$$" + $0 + "$$" }))
        if narrow { #expect(scrollCount >= 2) }
    }
}
#endif
