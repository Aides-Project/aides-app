import AppKit
import Foundation
import SwiftUI

struct ChatMarkdownView: View {
    @Environment(\.desktopPalette) private var palette
    let source: String
    var streaming = false

    @ViewState private var cache = ChatMarkdownCache()
    @Environment(\.selectionContext) private var selection
    @Environment(\.displayScale) private var displayScale
    @Environment(\.desktopTypography) private var typography
    private var bodySize: CGFloat { typography.contentSize }
    private var codeSize: CGFloat { typography.codeSize }

    var body: some View {
        if streaming || source.utf8.count > 4_096 {
            ChatLongMarkdown(source: source, streaming: streaming, render: render)
        } else {
            render(cache.document(for: source))
        }
    }

    private func render(_ document: ChatMarkdownDocument) -> some View {
        let sections = ForEach(document.sections.indices, id: \.self) { index in
            sectionView(document.sections[index])
                .chatReadingSection(index)
                .padding(.top, spacing(before: index, in: document))
        }
        return Group {
            if document.sections.count > 48 {
                LazyVStack(alignment: .leading, spacing: 0) { sections }
            } else {
                VStack(alignment: .leading, spacing: 0) { sections }
            }
        }
        .desktopContentFont()
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func spacing(before index: Int, in document: ChatMarkdownDocument) -> CGFloat {
        guard index > 0 else { return 0 }
        if document.sections[index - 1].isHeading { return bodySize * 0.75 }
        return bodySize * (document.sections[index].isListItem ? 0.31 : 0.7)
    }

    @ViewBuilder
    private func sectionView(_ section: ChatMarkdownDocument.Section) -> some View {
        switch section {
        case .block(let block):
            MarkdownIndent(depth: block.listDepth, quoteDepth: block.quoteDepth, bodySize: bodySize) {
                HStack(alignment: .top, spacing: 8) {
                    if let done = block.checked {
                        Image(systemName: done ? "checkmark.square" : "square")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(done ? L10n.text("Completed task") : L10n.text("Incomplete task"))
                    } else if block.isListItem {
                        Text(block.listMarker ?? " ")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .accessibilityHidden(block.listMarker == nil)
                    }
                    blockView(block)
                        .layoutPriority(1)
                }
            }
            .modifier(QuoteStyle(depth: block.quoteDepth))
        case .table(let table):
            ChatMarkdownPages(table: table) { page in
                let widths = tableColumnWidths(table, page: page)
                ScrollView(.horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                        ForEach(page.rows, id: \.self) { index in
                            GridRow {
                                ForEach(page.columns, id: \.self) { column in
                                    let row = table.rows[index]
                                    inlineText(row.cells[column] ?? AttributedString(), bold: row.isHeader)
                                        .fontWeight(row.isHeader ? .semibold : .regular)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .frame(width: widths[column - page.columns.lowerBound],
                                               alignment: columnAlignment(table.columns[column]))
                                }
                            }
                            .background(index.isMultiple(of: 2) ? palette.shade.color : Color.clear)
                        }
                    }
                }
                // Keep the outer edge stationary while the columns scroll beneath it.
                .frame(maxWidth: widths.reduce(0, +), alignment: .leading)
                .clipShape(.rect(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(palette.edge.color).allowsHitTesting(false) }
            }
        }
    }

    @ViewBuilder
    private func blockView(_ block: ChatMarkdownDocument.Block) -> some View {
        switch block.kind {
        case .header(level: let level):
            let size = bodySize * max(1.0, 1.62 - Double(level - 1) * 0.14) - 2
            inlineText(block.text,headingSize:size)
                .font(.system(size: size, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
        case .codeBlock(let language):
            ChatCodeView(source: String(block.text.characters), syntax: ChatCodeSyntax(language), streaming: streaming)
        case .thematicBreak:
            Rectangle().fill(palette.edge.color).frame(height: 1).accessibilityHidden(true)
        default:
            inlineText(block.text)
        }
    }

    private var inlineCodeInset: CGFloat { 4 + 1 / displayScale }

    private var inlineCodeGap: Text {
        // Reserve advance for the background overhang and the visible gap beside it.
        let width = inlineCodeInset + max(3, bodySize * 0.18)
        return Text(verbatim: "\u{2002}").font(.system(size: width * 2))
    }

    private func inlineText(_ source: AttributedString, headingSize: CGFloat? = nil, bold: Bool = false) -> some View {
        let codeRuns = source.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
        return Group {
            if ChatMathText.containsMath(source) {
                ChatMathText(source: source, headingSize: headingSize, bold: bold, streaming: streaming)
            } else if selection != nil && !streaming {
                SelectionText(rich:source,headingSize:headingSize,bold:bold)
            } else if codeRuns.isEmpty {
                Text(source)
            } else {
                textWithMarkedCode(source, codeRuns: codeRuns)
                    .textRenderer(InlineCodeBackground(horizontalInset: inlineCodeInset, fill: palette.shade.color))
            }
        }
        .tint(palette.link)
        .lineSpacing(bodySize * 0.30)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func textWithMarkedCode(_ source: AttributedString, codeRuns: [AttributedString.Runs.Run]) -> Text {
        var text: Text?
        var start = source.startIndex
        for run in codeRuns {
            if start < run.range.lowerBound {
                append(Text(AttributedString(source[start..<run.range.lowerBound])), to: &text)
            }
            if run.range.lowerBound > source.startIndex { append(inlineCodeGap, to: &text) }
            let code = Text(AttributedString(source[run.range]))
                .font(.system(size: codeSize, design: .monospaced))
                .customAttribute(InlineCode())
            append(code, to: &text)
            if run.range.upperBound < source.endIndex { append(inlineCodeGap, to: &text) }
            start = run.range.upperBound
        }
        if start < source.endIndex {
            append(Text(AttributedString(source[start..<source.endIndex])), to: &text)
        }
        return text ?? Text(source)
    }

    private func append(_ next: Text, to text: inout Text?) {
        if let previous = text {
            text = Text("\(previous)\(next)")
        } else {
            text = next
        }
    }

    private func tableColumnWidths(_ table: ChatMarkdownDocument.Table, page: ChatMarkdownPage) -> [CGFloat] {
        let bodyFont = NSFont.systemFont(ofSize: bodySize)
        let headerFont = NSFont.systemFont(ofSize: bodySize, weight: .semibold)
        let codeFont = NSFont.monospacedSystemFont(ofSize: codeSize, weight: .regular)
        let maximum = min(400, max(180, bodySize * 16))

        return page.columns.map { column in
            let width = page.rows.reduce(CGFloat(0)) { widest, index in
                let row = table.rows[index]
                guard let cell = row.cells[column] else { return widest }
                let textFont = row.isHeader ? headerFont : bodyFont
                let estimate = cell.runs.reduce(CGFloat(0)) { estimate, run in
                    let font = run.inlinePresentationIntent?.contains(.code) == true ? codeFont : textFont
                    let text = String(cell[run.range].characters) as NSString
                    return estimate + text.size(withAttributes: [.font: font]).width
                }
                return max(estimate, widest)
            }
            // Grid must measure each wrapped row at the same width used for placement.
            return min(maximum, max(60, ceil(width) + 28))
        }
    }

    private func columnAlignment(_ column: PresentationIntent.TableColumn) -> Alignment {
        switch column.alignment {
        case .left: .leading
        case .center: .center
        case .right: .trailing
        @unknown default: .leading
        }
    }
}

/// Bound both dimensions. Very wide tables page across the columns of the
/// same row range first. Every page repeats the original formatted header.
struct ChatMarkdownPage {
    let index: Int
    let count: Int
    let rows: [Int]
    let columns: Range<Int>

    init(_ table: ChatMarkdownDocument.Table, index requested: Int) {
        let header = table.rows.first?.isHeader == true ? 1 : 0
        let width = 12
        let across = max(1, (table.columns.count + width - 1) / width)
        let height = min(12, 48 / min(width, max(1, table.columns.count)))
        let down = max(1, (table.rows.count - header + height - 1) / height)
        count = across * down
        index = min(max(0, requested), count - 1)
        let column = (index % across) * width
        let row = header + (index / across) * height
        columns = column..<min(column + width, table.columns.count)
        rows = (header == 1 ? [0] : []) + Array(row..<min(row + height, table.rows.count))
    }
}

struct ChatMarkdownPages<PageView: View>: View {
    let table: ChatMarkdownDocument.Table
    @ViewBuilder let content: (ChatMarkdownPage) -> PageView
    @ViewState private var index = 0

    var body: some View {
        let page = ChatMarkdownPage(table, index: index)
        VStack(alignment: .leading, spacing: 6) {
            content(page)
            if page.count > 1 {
                HStack(spacing: 8) {
                    Button { index = page.index - 1 } label: {
                        Label(L10n.text("Previous page"), systemImage: "chevron.left")
                    }
                    .disabled(page.index == 0)
                    .accessibilityIdentifier("chat-markdown-previous")
                    Text(verbatim: "\(page.index + 1) / \(page.count)")
                        .monospacedDigit().foregroundStyle(.secondary)
                    Button { index = page.index + 1 } label: {
                        Label(L10n.text("Next page"), systemImage: "chevron.right")
                    }
                    .disabled(page.index + 1 == page.count)
                    .accessibilityIdentifier("chat-markdown-next")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.desktopFlat)
                .desktopUIFont(.callout)
            }
        }
    }
}

/// One entry per message view, never shared across chats or workspaces.
/// Only parsed, unstyled text is cached. Typography and colors remain live.
@MainActor
private final class ChatMarkdownCache {
    private var entry: (source: String, document: ChatMarkdownDocument)?

    func document(for source: String) -> ChatMarkdownDocument {
        if let entry, entry.source.utf8.elementsEqual(source.utf8) { return entry.document }
        let document = ChatMarkdownDocument(source)
        entry = (source, document)
        return document
    }
}

private struct InlineCode: TextAttribute {}

private struct InlineCodeBackground: TextRenderer {
    let horizontalInset: CGFloat
    let fill: Color
    private let verticalInset: CGFloat = 2

    var displayPadding: EdgeInsets {
        EdgeInsets(top: verticalInset, leading: horizontalInset, bottom: verticalInset, trailing: horizontalInset)
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line where run[InlineCode.self] != nil {
                let bounds = run.typographicBounds.rect.insetBy(dx: -horizontalInset, dy: -verticalInset)
                let pill = Path(roundedRect: bounds, cornerRadius: 5)
                context.fill(pill, with: .color(fill))
            }
            context.draw(line)
        }
    }
}

private struct MarkdownIndent: Layout {
    let depth: Int
    let quoteDepth: Int
    let bodySize: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let indent = indentation(at: width)
        let child = view.sizeThatFits(ProposedViewSize(width: width.map { max(0, $0 - indent) }, height: proposal.height))
        return CGSize(width: width ?? child.width + indent, height: child.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let view = subviews.first else { return }
        let indent = indentation(at: bounds.width)
        view.place(
            at: CGPoint(x: bounds.minX + indent, y: bounds.minY), anchor: .topLeading,
            proposal: ProposedViewSize(width: max(0, bounds.width - indent), height: bounds.height)
        )
    }

    private func indentation(at width: CGFloat?) -> CGFloat {
        let desired = (CGFloat(max(depth - 1, 0)) * 1.125 + CGFloat(quoteDepth) * 0.75) * bodySize
        // Preserve space for text even when generated Markdown nests many levels.
        return min(desired, (width ?? 320) * 0.30)
    }
}

private struct QuoteStyle: ViewModifier {
    @Environment(\.desktopPalette) private var palette
    let depth: Int

    @ViewBuilder
    func body(content: Content) -> some View {
        if depth > 0 {
            content
                .overlay(alignment: .leading) {
                    Rectangle().fill(palette.edge.color).frame(width: 3)
                }
        } else {
            content
        }
    }
}

struct ChatCopyButton: View {
    let value: () -> String
    let label: String
    let canCopy: @MainActor () -> Bool
    @ViewState private var copied = false

    init(value: @autoclosure @escaping () -> String, label: String, canCopy: @escaping @MainActor () -> Bool = { true }) {
        self.value = value
        self.label = label
        self.canCopy = canCopy
    }

    var body: some View {
        Button {
            guard canCopy() else { return }
            let text = value()
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(text, forType: .string)
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .desktopUIFont(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(.rect)
        }
        .buttonStyle(DesktopIconButtonStyle())
        .help(copied ? L10n.text("Copied") : label)
        .accessibilityLabel(copied ? L10n.text("Copied") : label)
        .task(id: copied) {
            if copied {
                try? await Task.sleep(for: .milliseconds(1400))
                if !Task.isCancelled { copied = false }
            }
        }
    }
}
