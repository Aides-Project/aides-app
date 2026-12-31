import AppKit
import SwiftUI

struct ChatMathBlock: View {
    let context: ChatBlockContext
    @Environment(\.desktopTypography) private var typography

    var body: some View {
        if let raw = context.block.text, !raw.isEmpty, context.block.artifact == nil, context.block.payload == nil,
           context.message.privateReplyExpiry == nil, context.isVisible {
            let metrics = ChatReadingMetrics(typography)
            ChatDisplayFormula(raw: raw, formula: ChatInlineFormula(raw, metrics: metrics, display: true),
                               metrics: metrics, canCopy: { context.isVisible && context.message.privateReplyExpiry == nil })
        } else {
            context.fallback
        }
    }
}

extension ChatInlineFormula {
    init?(_ source: String, metrics: ChatReadingMetrics, display: Bool) {
        let size = display ? metrics.displayMathSize : metrics.inlineMathSize
        guard let expression = ChatLaTeX(source),
              let layout = ChatMathLayout(expression, size: size, display: display) else { return nil }
        self.init(layout: layout, alternative: expression.spoken(language: DesktopLocalization.shared.language.resolved))
    }
}

private struct ChatDisplayFormula: View {
    let raw: String
    let formula: ChatInlineFormula?
    let metrics: ChatReadingMetrics
    let canCopy: @MainActor () -> Bool

    var body: some View {
        if let formula {
            // Symmetric gutters keep the copy control out of the equation's
            // center. If even one gutter would overlap, give TeX the full row.
            ViewThatFits(in: .horizontal) {
                equation(formula)
                    .padding(.horizontal, 32)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .trailing) { copyButton }
                VStack(alignment: .trailing, spacing: 0) {
                    ViewThatFits(in: .horizontal) {
                        equation(formula).frame(maxWidth: .infinity)
                        ScrollView(.horizontal) { equation(formula) }
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    copyButton
                }
            }
            .frame(maxWidth: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L10n.text("Unsupported or oversized formula. Showing LaTeX."))
                        .desktopUIFont(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    copyButton
                }
                SelectionText(rich: AttributedString(raw), style: .code, canCopy: canCopy)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var copyButton: some View {
        ChatCopyButton(value: raw, label: L10n.text("Copy LaTeX"), canCopy: canCopy)
            .accessibilityIdentifier("chat-math-copy")
    }

    private func equation(_ formula: ChatInlineFormula) -> some View {
        var text = AttributedString(raw)
        text[ChatMathSpan.self] = .init(number: 0, display: true)
        return SelectionText(rich: text, formulas: [0: formula], lineHeight: formula.layout.height, canCopy: canCopy)
            .frame(width: ceil(formula.layout.width))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, metrics.displayMathSize * 0.33)
            .accessibilityLabel(Text(verbatim: formula.alternative))
            .accessibilityIdentifier("chat-math-display")
    }
}

struct ChatMathText: View {
    let source: AttributedString
    let headingSize: CGFloat?
    let bold: Bool
    let streaming: Bool
    var weight: NSFont.Weight?
    var lineHeight: CGFloat?
    var foreground: Color?
    var numeric = false
    var alignment: NSTextAlignment = .left

    @Environment(\.desktopTypography) private var typography
    @Environment(\.selectionContext) private var selection
    @ViewState private var inlineLimit: CGFloat = 190

    nonisolated static func containsMath(_ source: AttributedString) -> Bool {
        source.runs.contains { $0[ChatMathSpan.self] != nil }
    }

    nonisolated static func startsWithDisplay(_ source: AttributedString) -> Bool {
        source.runs.first { !source[$0.range].characters.allSatisfy(\.isWhitespace) }?[ChatMathSpan.self]?.display == true
    }

    nonisolated static func endsWithDisplay(_ source: AttributedString) -> Bool {
        source.runs.last { !source[$0.range].characters.allSatisfy(\.isWhitespace) }?[ChatMathSpan.self]?.display == true
    }

    var body: some View {
        if streaming {
            // Transient/private replies don't acquire extra actions or cached images.
            Text(source)
        } else {
            let metrics = ChatReadingMetrics(typography)
            let sections = Self.pieces(source, metrics: metrics, width: inlineLimit)
            VStack(alignment: .leading, spacing: metrics.spacing(from: .paragraph, to: .rich)) {
                ForEach(sections.indices, id: \.self) { i in
                    switch sections[i] {
                    case .display(let raw, let formula):
                        ChatDisplayFormula(raw: raw, formula: formula, metrics: metrics,
                                           canCopy: { selection?.active() != false })
                    case .paragraph(let text, let inline):
                        SelectionText(rich: text, headingSize: headingSize, bold: bold, formulas: inline,
                                      weight: weight, lineHeight: lineHeight, foreground: foreground,
                                      numeric: numeric, alignment: alignment)
                            .accessibilityActions { copyActions(text, inline: inline) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: alignment == .right ? .trailing : alignment == .center ? .center : .leading)
            .onGeometryChange(for: CGFloat.self) { min(190, floor($0.size.width)) } action: { width in
                if width > 0 { inlineLimit = width }
            }
        }
    }

    private func copyActions(_ text: AttributedString, inline: [Int: ChatInlineFormula]) -> some View {
        let choices = text.runs.compactMap { run -> (String, String)? in
            guard let span = run[ChatMathSpan.self], let formula = inline[span.number] else { return nil }
            return (String(text[run.range].characters), formula.alternative)
        }
        return ForEach(choices.indices, id: \.self) { index in
            Button {
                guard selection?.active() != false else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(choices[index].0, forType: .string)
            } label: {
                let number = (index + 1).formatted(.number.locale(L10n.locale))
                Text(verbatim: L10n.text("Copy LaTeX \(number). \(choices[index].1)", id: "math.copyInline"))
            }
        }
    }

    enum Piece {
        case display(String, ChatInlineFormula?)
        case paragraph(AttributedString, [Int: ChatInlineFormula])
    }

    static func pieces(_ source: AttributedString, metrics: ChatReadingMetrics, width: CGFloat) -> [Piece] {
        var result: [Piece] = []
        var start = source.startIndex
        var inline: [Int: ChatInlineFormula] = [:]
        func flush(until end: AttributedString.Index) {
            guard start < end else { return }
            var content = AttributedString(source[start..<end])
            // A soft line break adjoining a display is a space after Markdown
            // parsing. It should not indent the next paragraph by one glyph.
            if start != source.startIndex, content.characters.first == " " {
                content.characters.removeFirst()
            }
            if !content.characters.allSatisfy(\.isWhitespace) { result.append(.paragraph(content, inline)) }
            inline = [:]
        }
        for run in source.runs {
            guard let span = run[ChatMathSpan.self] else { continue }
            let raw = String(source[run.range].characters)
            if !span.display {
                guard let formula = ChatInlineFormula(raw, metrics: metrics, display: false) else { continue }
                if formula.layout.width <= min(width, 190), formula.layout.height <= metrics.bodySize * 3 {
                    inline[span.number] = formula
                    continue
                }
            }
            // A promoted formula needs display-style limits as well as a
            // horizontal scroll view. Never stretch a previously inline image.
            flush(until: run.range.lowerBound)
            result.append(.display(raw, ChatInlineFormula(raw, metrics: metrics, display: true)))
            start = run.range.upperBound
        }
        flush(until: source.endIndex)
        return result
    }
}
