import AidesCore
import Foundation

/// Coordinates and selections refer to the signed chart's original rows.
/// Only adjacent observations in the same run can be joined or filled.
struct ChatTrendPlot {
    struct Sample {
        let index: Int
        let x: Double
        let y: Double?
        let startsRun: Bool
    }

    let series: [[Sample]]
    let ticks: [(value: Double, label: String)]
    let x, y: ClosedRange<Double>
    let values: ClosedRange<Double>
    let hasGaps: Bool

    enum Failure: Error {
        case ambiguousAxis, noValues
    }

    init(chart: ChatChart, visibleIndices: [Int]) throws {
        let visible = Set(visibleIndices)
        let numeric = chart.points.contains { $0.x != nil }
        var coordinates = [Double]()
        if numeric {
            coordinates = chart.points.compactMap(\.x)
            guard coordinates.count == chart.points.count else { throw Failure.ambiguousAxis }
            ticks = []
        } else {
            let labels = chart.points.compactMap(\.label)
            guard labels.count == chart.points.count else { throw Failure.ambiguousAxis }
            // Preserve the order of first appearance for categorical labels. ISO
            // days and months are civil periods, independent of device time zone.
            var ordinals = [String: Double]()
            for label in labels where ordinals[label] == nil { ordinals[label] = Double(ordinals.count) }
            if let length = labels.first?.utf8.count, length == 10 || length == 7,
               labels.allSatisfy({ $0.utf8.count == length }) {
                var periods = [String: Double]()
                for label in ordinals.keys {
                    guard let ordinal = Self.period(label) else { break }
                    periods[label] = ordinal
                }
                if periods.count == ordinals.count { ordinals = periods }
            }
            coordinates = labels.compactMap { ordinals[$0] }
            ticks = ordinals.map { ($1, $0) }.sorted { $0.0 < $1.0 }
        }
        guard let left = coordinates.min(), let right = coordinates.max() else { throw Failure.noValues }
        x = Self.axis(left, right)
        var names = [String?: Int]()
        var groups = [[Int]]()
        for (i, point) in chart.points.enumerated() {
            let group = names[point.series] ?? groups.count
            if group == groups.count {
                names[point.series] = group
                groups.append([])
            }
            groups[group].append(i)
        }
        var samples = [[Sample]](repeating: [], count: groups.count)
        var low = Double.infinity, high = -Double.infinity
        var gaps = false
        for (key, group) in groups.enumerated() where group.contains(where: visible.contains) {
            var last: Double?
            var connected = false
            for i in group.sorted(by: { coordinates[$0] < coordinates[$1] }) {
                let coordinate = coordinates[i]
                guard last != coordinate else { throw Failure.ambiguousAxis }
                let skipped = !numeric && last.map { coordinate - $0 > 1 } == true
                last = coordinate
                guard visible.contains(i) else { connected = false; continue }
                let value = chart.points[i].y
                if skipped || value == nil { gaps = true }
                samples[key].append(Sample(index: i, x: coordinate, y: value,
                                           startsRun: !connected || skipped || value == nil))
                connected = value != nil
                if let value {
                    low = min(low, value)
                    high = max(high, value)
                }
            }
        }
        guard low.isFinite else { throw Failure.noValues }
        values = low...high
        y = chart.kind == .area ? Self.axis(min(0, low), max(0, high)) : Self.axis(low, high)
        series = samples
        hasGaps = gaps
    }

    private static func axis(_ low: Double, _ high: Double) -> ClosedRange<Double> {
        if low == high { return (low - 1)...(high + 1) }
        return low...high
    }

    /// Strict YYYY-MM or YYYY-MM-DD. Do not normalize invalid dates or
    /// interpret arbitrary strings as timestamps, intervals or code.
    private static func period(_ label: String) -> Double? {
        let parts = label.split(separator: "-", omittingEmptySubsequences: false)
        guard (parts.count == 2 || parts.count == 3), parts[0].utf8.count == 4,
              parts.dropFirst().allSatisfy({ $0.utf8.count == 2 }),
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let year = Int(parts[0]), year > 0, let month = Int(parts[1]), (1...12).contains(month)
        else { return nil }
        guard parts.count == 3 else { return Double(year * 12 + month) }
        guard let day = Int(parts[2]) else { return nil }
        let date = DateComponents(calendar: Calendar(identifier: .iso8601), timeZone: .gmt,
                                  year: year, month: month, day: day)
        guard date.isValidDate, let instant = date.date else { return nil }
        return instant.timeIntervalSince1970 / 86_400
    }

    /// Zoom only along the sequence. Keeping the value axis fixed preserves
    /// comparisons and keeps an area's zero baseline in view.
    struct Viewport {
        let plot: ChatTrendPlot
        let box: CGRect
        let zoom, offset: Double

        init(plot: ChatTrendPlot, box: CGRect, zoom: Double, offset: Double) {
            self.plot = plot
            self.box = box
            self.zoom = min(8, max(1, zoom))
            self.offset = Self.clamp(offset, zoom: self.zoom)
        }

        private static func clamp(_ offset: Double, zoom: Double) -> Double {
            let limit = (1 - 1 / zoom) / 2
            return min(limit, max(-limit, offset))
        }

        func dragged(_ dx: CGFloat) -> Double {
            Self.clamp(offset - dx / box.width / zoom, zoom: zoom)
        }

        func x(_ value: Double) -> CGFloat {
            let fraction = (value - plot.x.lowerBound) / (plot.x.upperBound - plot.x.lowerBound)
            return box.midX + (fraction - 0.5 - offset) * zoom * box.width
        }

        func y(_ value: Double) -> CGFloat {
            let fraction = (plot.y.upperBound - value) / (plot.y.upperBound - plot.y.lowerBound)
            return box.minY + fraction * box.height
        }

        func position(_ sample: Sample) -> CGPoint {
            CGPoint(x: x(sample.x), y: sample.y.map(y) ?? box.maxY + 7)
        }

        func nearest(_ location: CGPoint) -> Int? {
            var best: Int?
            var distance: CGFloat = 18 * 18
            for group in plot.series {
                for sample in group {
                    let p = position(sample)
                    guard p.x >= box.minX - 0.01, p.x <= box.maxX + 0.01 else { continue }
                    let dx = p.x - location.x, dy = p.y - location.y
                    let squared = dx * dx + dy * dy
                    if squared < distance { best = sample.index; distance = squared }
                }
            }
            return best
        }
    }
}
