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
        if !streaming, source.utf8.count > 4_096 {
            ChatLongMarkdown(source: source, render: render).id(source)
        } else {
            render(streaming ? ChatMarkdownDocument(source) : cache.document(for: source))
        }
    }

    private func render(_ document: ChatMarkdownDocument) -> some View {
        let sections = ForEach(document.sections.indices, id: \.self) { index in
            sectionView(document.sections[index])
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

/// Parse long durable answers away from the main actor. The selection,
/// original text and copy action still belong to the message. A recycled
/// view cannot publish an earlier task's result into a replacement message.
private struct ChatLongMarkdown<BodyView: View>: View {
    let source: String
    let render: (ChatMarkdownDocument) -> BodyView
    @ViewState private var result: ChatMarkdownDocument?
    @ViewState private var height: CGFloat?
    @ViewState private var visible = false

    var body: some View {
        Group {
            if let result {
                render(result)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured in
                        if measured > 0 && measured.isFinite { height = measured }
                    }
            } else {
                Color.clear.frame(height: height ?? 280)
                    .overlay { ProgressView().controlSize(.small) }
            }
        }
        .onScrollVisibilityChange(threshold: 0.001) { visible = $0 }
        .task(id: visible) {
            guard visible else { result = nil; return }
            guard result == nil else { return }
            let document = await ChatMarkdownDocument.parse(source)
            if !Task.isCancelled { result = document }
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

private struct ChatMarkdownPages<PageView: View>: View {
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
        if let entry, entry.source == source { return entry.document }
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

struct ChatMarkdownDocument {
    @concurrent static func parse(_ text: String) async -> Self? {
        guard !Task.isCancelled else { return nil }
        let result = Self(text)
        return Task.isCancelled ? nil : result
    }

    struct Block {
        let components: [PresentationIntent.IntentType]
        var text = AttributedString()
        var listMarker: String?
        var checked: Bool?

        var kind: PresentationIntent.Kind { components.first?.kind ?? .paragraph }
        var listDepth: Int {
            components.count { if case .listItem = $0.kind { true } else { false } }
        }
        var isListItem: Bool { listDepth > 0 }
        var quoteDepth: Int {
            components.count { if case .blockQuote = $0.kind { true } else { false } }
        }
    }

    struct Row {
        let identity: Int
        let isHeader: Bool
        var cells: [Int: AttributedString] = [:]
    }

    struct Table {
        let identity: Int
        let columns: [PresentationIntent.TableColumn]
        var rows: [Row] = []
    }

    enum Section {
        case block(Block)
        case table(Table)

        var isListItem: Bool {
            if case .block(let block) = self { block.isListItem } else { false }
        }

        var isHeading: Bool {
            guard case .block(let block) = self, case .header = block.kind else { return false }
            return true
        }
    }

    var sections: [Section] = []

    init(_ source: String) {
        let math = ChatMathMarkdown(source)
        var options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible
        )
        options.appliesSourcePositionAttributes = source.contains("[") || source.utf8.contains(13)
        guard let raw = try? AttributedString(markdown: math.markdown, options: options) else {
            sections = [.block(Block(components: [], text: AttributedString(source)))]
            return
        }
        let parsed = math.restore(raw)
        var blocks: [Block] = []
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            var content = AttributedString(parsed[run.range])
            content.presentationIntent = nil
            content.imageURL = nil
            if let url = run.link, !["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                content.link = nil
            }
            if let image = run.imageURL {
                // Never load an image during Markdown layout. An explicit
                // external link is distinct from a host-issued gallery.
                let alt = String(content.characters).replacing("\u{fffc}", with: "")
                if let host = image.host, !host.isEmpty, image.user == nil, image.password == nil,
                   ["http", "https"].contains(image.scheme?.lowercased() ?? "") {
                    content = AttributedString(alt.isEmpty ? host : "\(alt) (\(host))")
                    content.link = image
                } else {
                    content = AttributedString(alt)
                }
            }
            if blocks.last?.components.first?.identity != components.first?.identity || blocks.isEmpty {
                blocks.append(Block(components: components))
            }
            if case .codeBlock = components.first?.kind,
               let position = run.markdownSourcePosition, let range = Range(position, in: math.markdown) {
                let normalized = String(content.characters)
                let original = Self.fencedSource(math.markdown[range], matching: normalized)
                content = AttributedString(original)
            }
            blocks[blocks.count - 1].text.append(content)
        }

        var seenListItems: Set<Int> = []
        for var block in blocks {
            if let cell = tableCell(for: block) {
                append(cell, text: block.text)
                continue
            }
            if let index = block.components.firstIndex(where: {
                if case .listItem = $0.kind { true } else { false }
            }),
               case .listItem(ordinal: let number) = block.components[index].kind,
               seenListItems.insert(block.components[index].identity).inserted {
                let list = block.components.dropFirst(index + 1).first
                block.listMarker = list?.kind == .orderedList ? "\(number)." : "•"
                // Confirm the marker in the unparsed source. Escaped brackets,
                // inline code, links and later paragraphs are not checkboxes.
                if case .paragraph = block.kind, let first = block.text.runs.first,
                   first.inlinePresentationIntent == nil, first.link == nil,
                   let position = first.markdownSourcePosition, let range = Range(position, in: math.markdown) {
                    let marker = String(math.markdown[range].prefix(4))
                    if ["[ ] ", "[x] ", "[X] "].contains(marker), block.text.characters.starts(with: marker) {
                        block.checked = marker != "[ ] "
                        block.text.removeSubrange(block.text.startIndex..<block.text.characters.index(block.text.startIndex, offsetBy: 4))
                    }
                }
            }
            sections.append(.block(block))
        }
    }

    /// Foundation normalizes CRLF in code blocks. Restore the original
    /// line endings only if the exact fenced body agrees with the parser.
    /// Nested quote/list markers must never leak into the copied code.
    private static func fencedSource(_ raw: Substring, matching value: String) -> String {
        guard raw.first == "`" || raw.first == "~",
              let start = raw.firstIndex(where: \.isNewline),
              let end = raw.lastIndex(where: \.isNewline), start < end else { return value }
        let body = String(raw[raw.index(after: start)...end])
        return body.replacing("\r\n", with: "\n").replacing("\r", with: "\n").utf8.elementsEqual(value.utf8)
            ? body : value
    }

    private struct TableCell {
        let table: Table
        let row: Row
        let column: Int
    }

    private func tableCell(for block: Block) -> TableCell? {
        guard case .tableCell(columnIndex: let column) = block.kind,
              let table = block.components.first(where: {
                  if case .table = $0.kind { true } else { false }
              }), case .table(columns: let columns) = table.kind,
              let row = block.components.dropFirst().first else { return nil }
        return TableCell(
            table: Table(identity: table.identity, columns: columns),
            row: Row(identity: row.identity, isHeader: row.kind == .tableHeaderRow),
            column: column
        )
    }

    private mutating func append(_ cell: TableCell, text: AttributedString) {
        var table = cell.table
        if case .table(let previous) = sections.last, previous.identity == cell.table.identity {
            table = previous
            sections.removeLast()
        }
        if table.rows.last?.identity != cell.row.identity {
            table.rows.append(cell.row)
        }
        table.rows[table.rows.count - 1].cells[cell.column] = text
        sections.append(.table(table))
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
