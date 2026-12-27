import AidesCore
import Foundation

/// Keep every observation, including repeated (label, series) pairs. A mark
/// always identifies one row in the original table, never an invented zero.
struct ChatBarPlot {
    struct Bar {
        let index, series: Int
        let value, start, end: Double
    }

    struct Group {
        let label: String
        var bars: [Bar] = []
        private(set) var positive = 0.0
        private(set) var negative = 0.0
        private var sum = 0.0
        private var correction = 0.0
        var total: Double { sum + correction }

        init(label: String) { self.label = label }

        mutating func append(index: Int, series: Int, value: Double, stacked: Bool) {
            let start = stacked ? (value < 0 ? negative : positive) : 0
            let end = start + value
            positive = max(positive, end)
            negative = min(negative, end)
            bars.append(Bar(index: index, series: series, value: value, start: start, end: end))

            // Small refunds must survive cancellation of much larger entries.
            let next = sum + value
            correction += abs(sum) >= abs(value) ? (sum - next) + value : (value - next) + sum
            sum = next
        }
    }

    let groups: [Group]
    let order: [Int]
    let category: [Int: Int]
    let horizontal, stacked: Bool
    let range: ClosedRange<Double>
    let observations: ClosedRange<Double>
    let singleSeries: Bool
    var simpleColumns: Bool {
        singleSeries && !horizontal && !stacked && groups.count <= 12 && groups.count == order.count
    }

    /// Never use the zero baseline (or the stacked extent) as an observation.
    /// Keep the original series ink after filtering a comparison down to one.
    func isPeak(_ bar: Bar) -> Bool {
        singleSeries && !stacked && bar.value == observations.upperBound
    }

    init?(chart: ChatChart, visibleIndices: [Int]) {
        guard [.bar, .horizontalBar, .stackedBar].contains(chart.kind),
              !visibleIndices.isEmpty, visibleIndices.allSatisfy(chart.points.indices.contains) else { return nil }
        horizontal = chart.kind == .horizontalBar
        stacked = chart.kind == .stackedBar
        var names: [String?: Int] = [:], positions: [String: Int] = [:], buckets: [Group] = []
        let visible = Set(visibleIndices)
        // Discover labels and series before filtering so hiding the first
        // series cannot reorder categories or change the other series' inks.
        for (index, point) in chart.points.enumerated() {
            guard let label = point.label, let value = point.y else { return nil }
            if positions[label] == nil {
                positions[label] = buckets.count
                buckets.append(Group(label: label))
            }
            if names[point.series] == nil { names[point.series] = names.count }
            guard visible.contains(index), let group = positions[label], let series = names[point.series] else { continue }
            buckets[group].append(index: index, series: series, value: value, stacked: stacked)
        }
        groups = buckets.filter { !$0.bars.isEmpty }
        let values = groups.lazy.flatMap(\.bars).map(\.value)
        guard let minimum = values.min(), let maximum = values.max() else { return nil }
        observations = minimum...maximum
        singleSeries = names.count == 1
        let low = groups.map(\.negative).min() ?? 0
        let high = groups.map(\.positive).max() ?? 0
        range = low < high ? low...high : -1...1
        order = groups.flatMap { $0.bars.map(\.index) }
        var lookup: [Int: Int] = [:]
        for (position, group) in groups.enumerated() {
            for bar in group.bars { lookup[bar.index] = position }
        }
        category = lookup
    }

    func next(after selected: Int?, forward: Bool) -> Int? {
        guard let selected, let old = order.firstIndex(of: selected) else {
            return forward ? order.first : order.last
        }
        return order[min(order.count - 1, max(0, old + (forward ? 1 : -1)))]
    }

    /// Zoom only the category axis. The full numeric scale and zero line
    /// remain visible for accurate comparison even when panning.
    struct Viewport {
        let plot: ChatBarPlot
        let box: CGRect
        let offset, step, limit: CGFloat
        let visible: Range<Int>

        init(plot: ChatBarPlot, box: CGRect, zoom: Double, offset: CGFloat) {
            self.plot = plot
            self.box = box
            let count = plot.groups.count
            let span = CGFloat(count) / min(8, CGFloat(count), max(1, zoom))
            step = max(1, plot.horizontal ? box.height : box.width) / span
            limit = max(0, CGFloat(count) - span)
            let first = min(limit, max(0, offset))
            self.offset = first
            visible = Int(first)..<min(count, Int(ceil(first + span)))
        }

        func dragged(by distance: CGSize) -> CGFloat {
            min(limit, max(0, offset - (plot.horizontal ? distance.height : distance.width) / step))
        }

        func revealing(_ category: Int) -> CGFloat {
            let target = CGFloat(category)
            let span = CGFloat(plot.groups.count) - limit
            return min(limit, max(0, min(target, max(offset, target + 1 - span))))
        }

        func center(_ group: Int) -> CGFloat {
            (plot.horizontal ? box.minY : box.minX) + (CGFloat(group) + 0.5 - offset) * step
        }

        func coordinate(_ value: Double) -> CGFloat {
            let fraction = (value - plot.range.lowerBound) / (plot.range.upperBound - plot.range.lowerBound)
            return plot.horizontal ? box.minX + fraction * box.width : box.maxY - fraction * box.height
        }

        func rect(group: Int, slot: Int) -> CGRect {
            let bars = plot.groups[group].bars
            let bar = bars[slot]
            let count = plot.stacked ? 1 : bars.count
            let pitch = min(64, step * 0.8 / CGFloat(count))
            let width = plot.singleSeries && !plot.stacked && count == 1
                ? min(40, step * 0.64) : pitch * 0.9
            let position = plot.stacked ? 0 : CGFloat(slot) - CGFloat(count - 1) / 2
            let origin = center(group) + position * pitch - width / 2
            let a = coordinate(bar.start), b = coordinate(bar.end)
            let low = min(a, b), length = abs(a - b)
            return plot.horizontal
                ? CGRect(x: low, y: origin, width: length, height: width)
                : CGRect(x: origin, y: low, width: width, height: length)
        }

        /// The label must stay inside its own slot, including a partially
        /// scrolled edge. A point's *value* should never be truncated to fit.
        func labelSpace(group: Int, slot: Int) -> CGFloat {
            let rect = rect(group: group, slot: slot)
            let center = plot.horizontal ? rect.midY : rect.midX
            let start = plot.horizontal ? box.minY : box.minX
            let end = plot.horizontal ? box.maxY : box.maxX
            let count = plot.stacked ? 1 : plot.groups[group].bars.count
            let pitch = count == 1 ? step : min(64, step * 0.8 / CGFloat(count))
            return max(0, min(pitch, 2 * min(center - start, end - center)) - 4)
        }

        func hit(_ location: CGPoint) -> Int? {
            guard box.insetBy(dx: -3, dy: -3).contains(location) else { return nil }
            let distance = plot.horizontal ? location.y - box.minY : location.x - box.minX
            let group = min(plot.groups.count - 1, max(0, Int(floor(offset + distance / step))))
            let bars = plot.groups[group].bars
            var nearby: Int?
            for slot in bars.indices {
                let frame = rect(group: group, slot: slot)
                if frame.contains(location) { return bars[slot].index }
                if frame.insetBy(dx: -3, dy: -3).contains(location) { nearby = bars[slot].index }
            }
            return nearby
        }
    }
}
