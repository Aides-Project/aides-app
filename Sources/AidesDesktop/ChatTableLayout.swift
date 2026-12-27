import AidesCore
import AppKit

/// Widths describe the whole source, not the visible page, sorted slice or filter result.
struct ChatTableLayout {
    struct Column {
        let alignment: NSTextAlignment
        let numeric: Bool
        let ideal: CGFloat
        let minimum: CGFloat
    }

    let headerSize: CGFloat
    let bodySize: CGFloat
    let columns: [Column]

    static func viewportHeight(rows: Int, metrics: ChatReadingMetrics, expanded: Bool = false) -> CGFloat {
        let count = CGFloat(max(2, min(expanded ? 16 : 7, rows)))
        return count * ceil(metrics.tableBodySize * 2.8) + ceil(metrics.tableHeaderSize * 2.8)
    }

    static func isDecimal(_ value: String) -> Bool {
        // Intentionally conservative. IDs, dates, currency strings, leading zeroes
        // and mixed columns must remain verbatim, left aligned and unspecialized.
        value.wholeMatch(of: /[+\-−]?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?%?/) != nil
    }

    init(_ table: ChatTable, metrics: ChatReadingMetrics) {
        self.init(metrics: metrics, indices: table.columns.indices, sortable: true) { index in
            var sample = Sample(header: table.columns[index])
            for row in table.rows {
                let cell = row[index]
                guard cell != .null else { continue }
                if case .number = cell {
                    sample.include(ChatTable.text(cell), numeric: true)
                } else {
                    sample.include(ChatTable.text(cell), numeric: false)
                }
            }
            return sample
        }
    }

    struct Sample {
        let header: String
        var explicit: NSTextAlignment?
        private(set) var numeric: Bool?
        private(set) var widest = ""
        private var score = 0

        init(header: String, explicit: NSTextAlignment? = nil) {
            self.header = header
            self.explicit = explicit
        }

        mutating func include(_ text: String, numeric isNumber: Bool) {
            numeric = (numeric ?? true) && isNumber
            // Bound work for very large sources. Measure one representative value
            // per column in the actual font. A wider outlier can still wrap.
            let length = text.utf8.prefix(128).count
            if length > score {
                widest = String(text.prefix(80))
                score = length
            }
        }
    }

    init(metrics: ChatReadingMetrics, indices: Range<Int>, sortable: Bool, sample: (Int) -> Sample) {
        let b = metrics.tableBodySize
        let h = metrics.tableHeaderSize
        bodySize = b
        headerSize = h
        let bodyFont = NSFont.systemFont(ofSize: b)
        let digits = NSFont.monospacedDigitSystemFont(ofSize: b, weight: .regular)
        let headerFont = NSFont.systemFont(ofSize: h, weight: .medium)
        columns = indices.map { index in
            let value = sample(index)
            let numeric = value.numeric == true
            let inset = Self.insets(index - indices.lowerBound, count: indices.count, size: b)
            let horizontal = inset.leading + inset.trailing
            let heading = (value.header as NSString).size(withAttributes: [.font: headerFont]).width
            let measured = (value.widest as NSString).size(withAttributes: [.font: numeric ? digits : bodyFont]).width
            let title = min(16 * b, heading + (sortable ? h : 0))
            let ideal = ceil(max(title, min(22 * b, measured), 2.3 * b) + horizontal + 4)
            let minimum = numeric ? ideal : min(ideal, 5.4 * b)
            return Column(alignment: value.explicit ?? (numeric ? .right : .left),
                          numeric: numeric, ideal: ideal, minimum: ceil(minimum))
        }
    }

    static func insets(_ index: Int, count: Int, size: CGFloat) -> (leading: CGFloat, trailing: CGFloat) {
        (size * (index == 0 ? 0.28 : 0.8), size * (index + 1 == count ? 0.3 : 0.8))
    }

    func widths(available: CGFloat) -> [CGFloat] {
        let ideal = columns.map(\.ideal)
        let minimum = columns.map(\.minimum)
        let smallest = minimum.reduce(0, +)
        let preferred = ideal.reduce(0, +)
        let width = floor(available)
        guard width > smallest, width.isFinite else { return minimum }
        let fraction = (width - smallest) / max(1, preferred - smallest)
        // Preserve compact numeric columns. Descriptive cells absorb wrapping
        // before the table needs its own horizontal scroll view.
        let values = columns.map { column in
            if width >= preferred { return column.ideal * width / preferred }
            return column.minimum + fraction * (column.ideal - column.minimum)
        }
        var total: CGFloat = 0
        return values.map { value in
            let previous = total.rounded()
            total += value
            return total.rounded() - previous
        }
    }
}
