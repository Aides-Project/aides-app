import AppKit
import SwiftUI

extension ChatTableLayout {
    init(markdown table: ChatMarkdownDocument.Table, columns: Range<Int>, metrics: ChatReadingMetrics) {
        self.init(metrics: metrics, indices: columns, sortable: false) { column in
            let alignment = table.columns[column].alignment
            let explicit: NSTextAlignment? = switch alignment {
            case .center: .center
            case .right: .right
            case .left: table.columnsWasAligned.contains(column) ? .left : nil
            @unknown default: nil
            }
            let title = table.rows.first.flatMap { $0.isHeader ? $0.cells[column] : nil }
            var sample = Sample(header: title.map { String($0.characters) } ?? "", explicit: explicit)
            for row in table.rows where !row.isHeader {
                guard let cell = row.cells[column], !cell.characters.isEmpty else { continue }
                let value = String(cell.characters)
                sample.include(value, numeric: Self.isDecimal(value))
            }
            return sample
        }
    }
}

struct ChatMarkdownTable: View {
    let table: ChatMarkdownDocument.Table
    let streaming: Bool
    @Environment(\.desktopTypography) private var typography
    @ViewState private var available: CGFloat = 0

    var body: some View {
        ChatMarkdownPages(table: table) { page in
            let layout = ChatTableLayout(markdown: table, columns: page.columns, metrics: ChatReadingMetrics(typography))
            let widths = layout.widths(available: available)
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(page.rows, id: \.self) { index in
                        Row(row: table.rows[index], columns: page.columns, layout: layout,
                            widths: widths, streaming: streaming)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
            .accessibilityElement(children: .contain)
        }
    }

    private struct Row: View {
        let row: ChatMarkdownDocument.Row
        let columns: Range<Int>
        let layout: ChatTableLayout
        let widths: [CGFloat]
        let streaming: Bool
        @Environment(\.desktopPalette) private var palette
        @ViewState private var hovered = false

        var body: some View {
            let size = row.isHeader ? layout.headerSize : layout.bodySize
            HStack(alignment: .top, spacing: 0) {
                ForEach(columns, id: \.self) { column in
                    let index = column - columns.lowerBound
                    let style = layout.columns[index]
                    let inset = ChatTableLayout.insets(index, count: columns.count, size: size)
                    let alignment: Alignment = style.alignment == .right ? .topTrailing :
                        style.alignment == .center ? .top : .topLeading
                    ChatMarkdownInline(source: row.cells[column] ?? AttributedString(), streaming: streaming,
                                       size: size, weight: row.isHeader ? .medium : .regular,
                                       lineHeight: size * 1.5, secondary: row.isHeader, numeric: style.numeric,
                                       alignment: style.alignment)
                        .padding(.leading, inset.leading)
                        .padding(.trailing, inset.trailing)
                        .frame(width: widths[index], alignment: alignment)
                        .accessibilityAddTraits(row.isHeader ? .isHeader : [])
                }
            }
            .frame(minHeight: size * 1.5, alignment: .top)
            .padding(.vertical, size * 0.65)
            .background(hovered && !row.isHeader ? palette.hover.background : Color.clear)
            .overlay(alignment: .bottom) {
                let edge = row.isHeader ? palette.edge.mix(palette.secondary, 0.26) : palette.edge
                Rectangle().fill(edge.color).frame(height: 1).allowsHitTesting(false).accessibilityHidden(true)
            }
            .onHover { hovered = $0 }
            .accessibilityElement(children: .contain)
        }
    }
}
