import AppKit
import SwiftUI

struct ChatMathBlock: View {
    let context: ChatBlockContext
    @Environment(\.desktopTypography) private var typography

    var body: some View {
        if let raw = context.block.text, !raw.isEmpty, context.block.artifact == nil, context.block.payload == nil {
            ChatDisplayFormula(raw: raw, formula: ChatInlineFormula(raw, size: typography.contentSize, display: true))
        } else {
            context.fallback
        }
    }
}

private extension ChatInlineFormula {
    init?(_ source: String, size: CGFloat, display: Bool) {
        guard let expression = ChatLaTeX(source),
              let layout = ChatMathLayout(expression, size: size * (display ? 1.18 : 1.08), display: display)
        else { return nil }
        self.init(layout: layout, alternative: expression.alternative)
    }
}

private struct ChatDisplayFormula: View {
    let raw: String
    let formula: ChatInlineFormula?
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            if let formula {
                ScrollView(.horizontal) {
                    Image(nsImage: formula.layout.image(color: NSColor(palette.text.color)))
                        .renderingMode(.template)
                        .foregroundStyle(palette.text.color)
                        .accessibilityLabel(Text(verbatim: formula.alternative))
                        .padding(.vertical, 5)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("Unsupported or oversized formula. Showing LaTeX."))
                        .desktopUIFont(.caption)
                        .foregroundStyle(.secondary)
                    SelectionText(raw, style: .code)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ChatCopyButton(value: raw, label: L10n.text("Copy LaTeX"))
        }
    }
}

struct ChatMathText: View {
    let source: AttributedString
    let headingSize: CGFloat?
    let bold: Bool
    let streaming: Bool

    @Environment(\.desktopTypography) private var typography

    static func containsMath(_ source: AttributedString) -> Bool {
        source.runs.contains { $0[ChatMathSpan.self] != nil }
    }

    var body: some View {
        if streaming {
            // Transient/private replies don't acquire extra actions or cached images.
            Text(source)
        } else {
            let sections = pieces()
            VStack(alignment: .leading, spacing: 6) {
                ForEach(sections.indices, id: \.self) { i in
                    switch sections[i] {
                    case .display(let raw, let formula):
                        ChatDisplayFormula(raw: raw, formula: formula)
                    case .paragraph(let text, let inline):
                        let formulas = text.runs.compactMap { run in
                            run[ChatMathSpan.self].map { _ in String(text[run.range].characters) }
                        }.uniquedMath
                        SelectionText(rich: text, headingSize: headingSize, bold: bold, formulas: inline)
                            .contextMenu { copyChoices(formulas) }
                        if let first = formulas.first {
                            if formulas.count == 1 {
                                Button(L10n.text("Copy LaTeX")) { copy(first) }.desktopLink().desktopUIFont(.callout)
                            } else {
                                DesktopActionMenu(L10n.text("Copy LaTeX")) { copyChoices(formulas) }
                            }
                        }
                    }
                }
            }
        }
    }

    private func copy(_ source: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(source, forType: .string)
    }

    private func copyChoices(_ formulas: [String]) -> some View {
        ForEach(formulas.indices, id: \.self) { index in
            Button { copy(formulas[index]) } label: {
                Text(verbatim: "\(L10n.text("Copy LaTeX"))  \(index + 1). \(formulas[index].prefix(48))")
            }
        }
    }

    private enum Piece {
        case display(String, ChatInlineFormula?)
        case paragraph(AttributedString, [Int: ChatInlineFormula])
    }

    private func pieces() -> [Piece] {
        var result: [Piece] = []
        var start = source.startIndex
        var inline: [Int: ChatInlineFormula] = [:]
        func flush(until end: AttributedString.Index) {
            guard start < end else { return }
            let content = AttributedString(source[start..<end])
            if !content.characters.allSatisfy(\.isWhitespace) { result.append(.paragraph(content, inline)) }
            inline = [:]
        }
        for run in source.runs {
            guard let span = run[ChatMathSpan.self] else { continue }
            let raw = String(source[run.range].characters)
            let size = headingSize ?? typography.contentSize
            let formula = ChatInlineFormula(raw, size: size, display: span.display)
            if !span.display, let formula, formula.layout.width <= 190, formula.layout.height <= size * 3 {
                inline[span.number] = formula
            } else if span.display || formula != nil {
                // Promote a large inline expression to a scrollable line rather
                // than truncating an unbreakable attachment in a narrow bubble.
                flush(until: run.range.lowerBound)
                result.append(.display(raw, formula))
                start = run.range.upperBound
            }
        }
        flush(until: source.endIndex)
        return result
    }
}

private extension Array where Element == String {
    var uniquedMath: [String] {
        var seen = Set<String>()
        return filter { seen.insert($0).inserted }
    }
}
