import AidesCore
import SwiftUI

/// Only the bounded output of the host's weekly renderer gets this reading
/// layout. A filename is never parsed as a URL or accepted as a file path.
struct ChatWeeklyReportFile: Sendable {
    let title: String
    let paragraphs: [String]
    let rows: [[String]]

    init?(_ download: ArtifactDownload, block: MessageBlock, isAssistant: Bool) {
        guard isAssistant, download.format == .markdown, download.access.purpose == .display,
              block.id == "weekly-report", block.kind == "file", block.artifact == download.access.reference,
              block.payload == nil, block.text == nil, download.byteCount <= 256 << 10,
              ["阅读周报.md", "Weekly reading report.md"].contains(block.fallback) else { return nil }
        let title = String(block.fallback.dropLast(3))
        let lines = String(decoding: download.data, as: UTF8.self).split(separator: "\n")
        guard (12...13).contains(lines.count), lines.first == "# \(title)",
              let start = lines.firstIndex(where: { $0.hasPrefix("| ") }), start == lines.count - 9,
              lines[start + 1] == "| --- | --- | ---: |" || lines[start + 1] == "| --- | ---: |" else { return nil }
        let columns = lines[start + 1].filter { $0 == "|" }.count - 1
        var table = [[String]]()
        for index in start..<lines.count where index != start + 1 {
            let line = lines[index]
            guard line.hasPrefix("| "), line.hasSuffix(" |") else { return nil }
            let cells = line.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false)
            guard cells.count == columns else { return nil }
            table.append(cells.map { Self.literal($0.trimmingCharacters(in: .whitespaces)) })
        }
        self.title = title
        paragraphs = lines[1..<start].map(String.init)
        rows = table
    }

    // Decode the numeric escapes produced by the host only into inert Text.
    // In particular, never ask a browser or Markdown parser to resolve them.
    private static func literal(_ text: String) -> String {
        text.replacing(#/&#([0-9]{1,3});/#) { match -> String in
            guard let code = UInt32(match.1), code < 127, code > 31,
                  let scalar = UnicodeScalar(code) else { return String(match.0) }
            return String(scalar)
        }
    }
}

struct ChatWeeklyFileReader: View {
    let report: ChatWeeklyReportFile
    let bookmark: DocumentBookmark
    @Environment(\.desktopTypography) private var typography
    @ViewState private var scroll: ScrollPosition

    init(report: ChatWeeklyReportFile, bookmark: DocumentBookmark) {
        self.report = report
        self.bookmark = bookmark
        _scroll = ViewState(initialValue: ScrollPosition(point: bookmark.offset))
    }

    var body: some View {
        let metrics = ChatReadingMetrics(typography)
        ScrollView {
            VStack(alignment: .leading, spacing: metrics.spacing(from: .paragraph, to: .paragraph)) {
                Text(verbatim: report.title)
                    .font(.system(size: metrics.headingSize(level: 3), weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                ForEach(report.paragraphs.indices, id: \.self) { index in
                    Text(verbatim: report.paragraphs[index])
                        .desktopContentFont()
                        .lineSpacing(ChatReadingMetrics.extraLineSpacing(font: .systemFont(ofSize: metrics.bodySize),
                                                                          target: metrics.bodyLineHeight))
                        .fixedSize(horizontal: false, vertical: true)
                }
                ScrollView(.horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                        ForEach(report.rows.indices, id: \.self) { row in
                            let cells = report.rows[row]
                            GridRow {
                                ForEach(cells.indices, id: \.self) { index in
                                    Text(verbatim: cells[index])
                                        .font(.system(size: row == 0 ? metrics.tableHeaderSize : metrics.tableBodySize,
                                                      weight: row == 0 ? .semibold : .regular))
                                        .monospacedDigit()
                                        .frame(maxWidth: index == 1 && cells.count == 3 ? metrics.bodySize * 18 : nil,
                                               alignment: .leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .gridColumnAlignment(index == cells.count - 1 ? .trailing : .leading)
                                }
                            }
                            if row == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
        .scrollPosition($scroll)
        .onScrollGeometryChange(for: CGPoint.self) { $0.contentOffset } action: { _, point in
            if scroll.isPositionedByUser { bookmark.offset = point }
        }
        .accessibilityIdentifier("chat-weekly-report")
        .textSelection(.disabled)
        .privacySensitive()
    }
}
