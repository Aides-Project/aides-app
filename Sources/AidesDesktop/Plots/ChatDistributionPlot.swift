import AidesCore
import Foundation

/// Statistics are derived from observations in the current series filter.
/// The viewport never changes the population, bin boundaries or quartiles.
struct ChatDistributionPlot {
    struct Sample {
        let index, series: Int
        let x, y: Double
    }

    struct Bin {
        let lower, upper: Double
        let closed: Bool
        let segments: [Segment]
        var count: Int { segments.last?.top ?? 0 }

        struct Segment {
            let series, base: Int
            let rows: [Int]
            var top: Int { base + rows.count }
        }
    }

    struct Box {
        let series: Int
        let lower, q1, median, q3, upper: Double
        let outliers: [Sample]

        init(sorted values: [Sample]) {
            series = values[0].series
            // R-7 (inclusive linear interpolation) with zero-based rank p(n−1).
            func quantile(_ p: Double) -> Double {
                let rank = p * Double(values.count - 1)
                let i = Int(rank)
                let a = values[i].y, b = values[min(i + 1, values.count - 1)].y
                return a.addingProduct(rank - Double(i), b - a)
            }
            q1 = quantile(0.25)
            median = quantile(0.5)
            q3 = quantile(0.75)
            let fence = (q1 - 1.5 * (q3 - q1))...(q3 + 1.5 * (q3 - q1))
            lower = values.first { fence.contains($0.y) }?.y ?? median
            upper = values.last { fence.contains($0.y) }?.y ?? median
            outliers = values.filter { !fence.contains($0.y) }
        }
    }

    let kind: ChatChart.Kind
    let samples: [Sample]
    let bins: [Bin]
    let boxes: [Box]
    let x, y: ClosedRange<Double>

    init?(chart: ChatChart, visibleIndices: [Int]) {
        guard [.histogram, .boxPlot, .scatter].contains(chart.kind),
              !visibleIndices.isEmpty, Set(visibleIndices).count == visibleIndices.count else { return nil }
        let data = ChatChartData(chart: chart, sha256: "")
        var rows = [Sample]()
        for index in visibleIndices {
            guard chart.points.indices.contains(index), let value = chart.points[index].y else { return nil }
            rows.append(Sample(index: index, series: data.series[index], x: chart.points[index].x ?? value, y: value))
        }
        rows.sort { $0.x == $1.x ? $0.index < $1.index : $0.x < $1.x }
        let low = rows[0].x, high = rows[rows.count - 1].x
        kind = chart.kind
        samples = rows
        x = Self.axis(low, high)
        switch chart.kind {
        case .histogram:
            bins = Self.histogram(rows, low: low, high: high)
            boxes = []
            y = 0...Double(bins.map(\.count).max() ?? 1)
        case .boxPlot:
            bins = []
            boxes = Dictionary(grouping: rows, by: \.series).sorted { $0.key < $1.key }
                .map { Box(sorted: $0.value) }
            y = 0...Double(boxes.count)
        default:
            bins = []
            boxes = []
            let values = rows.map(\.y)
            y = Self.axis(values.min()!, values.max()!)
        }
    }

    private static func axis(_ a: Double, _ b: Double) -> ClosedRange<Double> {
        let pad = a == b ? 1 : max((b - a) * 0.05, 32 * max(a.ulp, b.ulp))
        return (a - pad)...(b + pad)
    }

    private static func histogram(_ rows: [Sample], low: Double, high: Double) -> [Bin] {
        // Sturges. Compare against the very edges we display, avoiding a
        // different rounding result from flooring each normalized observation.
        let count = Int(ceil(log2(Double(rows.count)))) + 1
        var edges = [low]
        for i in 1..<count {
            let edge = low + Double(i) * (high - low) / Double(count)
            if edge > edges.last! && edge < high { edges.append(edge) }
        }
        edges.append(high)
        var start = 0
        return (1..<edges.count).map { i in
            let closed = i == edges.count - 1
            var end = start
            while end < rows.count && (closed || rows[end].x < edges[i]) { end += 1 }
            let groups = Dictionary(grouping: rows[start..<end], by: \.series)
            start = end
            var base = 0
            let parts = groups.sorted { $0.key < $1.key }.map { series, samples in
                defer { base += samples.count }
                return Bin.Segment(series: series, base: base, rows: samples.map(\.index))
            }
            return Bin(lower: edges[i - 1], upper: edges[i], closed: closed, segments: parts)
        }
    }

    func next(after index: Int?, forward: Bool) -> Int {
        guard let index, let current = samples.firstIndex(where: { $0.index == index }) else {
            return samples[forward ? 0 : samples.count - 1].index
        }
        return samples[min(samples.count - 1, max(0, current + (forward ? 1 : -1)))].index
    }

    func bin(for row: Int) -> (Bin, Bin.Segment)? {
        for bin in bins {
            if let part = bin.segments.first(where: { $0.rows.contains(row) }) { return (bin, part) }
        }
        return nil
    }

    struct Viewport {
        let plot: ChatDistributionPlot
        let box: CGRect
        let x, y: ClosedRange<Double>

        init(plot: ChatDistributionPlot, box: CGRect, zoom: Double, pan: CGSize) {
            self.plot = plot
            self.box = box
            func window(_ domain: ClosedRange<Double>, _ offset: Double) -> ClosedRange<Double> {
                let span = domain.upperBound - domain.lowerBound
                let width = span / min(8, max(1, zoom))
                let shift = max(0, min(span - width, (span - width) / 2 + offset * span))
                return (domain.lowerBound + shift)...(domain.lowerBound + shift + width)
            }
            x = window(plot.x, pan.width)
            y = plot.kind == .scatter ? window(plot.y, pan.height) : plot.y
        }

        func dragged(by delta: CGSize) -> CGSize {
            func offset(_ axis: ClosedRange<Double>, _ domain: ClosedRange<Double>, _ move: Double) -> Double {
                let span = domain.upperBound - domain.lowerBound
                let width = axis.upperBound - axis.lowerBound
                let limit = max(0, (1 - width / span) / 2)
                return min(limit, max(-limit, (axis.lowerBound - domain.lowerBound + move * width) / span - limit))
            }
            return CGSize(width: offset(x, plot.x, -delta.width / box.width),
                          height: offset(y, plot.y, delta.height / box.height))
        }

        func px(_ value: Double) -> CGFloat {
            box.minX + (value - x.lowerBound) / (x.upperBound - x.lowerBound) * box.width
        }

        func py(_ value: Double) -> CGFloat {
            box.maxY - (value - y.lowerBound) / (y.upperBound - y.lowerBound) * box.height
        }

        func midline(_ slot: Int) -> CGFloat {
            box.minY + (Double(slot) + 0.5) / Double(plot.boxes.count) * box.height
        }

        func rect(_ bin: Bin, _ segment: Bin.Segment) -> CGRect {
            let left = px(bin.lower), right = px(bin.upper)
            let width = bin.lower == bin.upper ? box.width * 0.44 : max(1, right - left)
            let top = py(Double(segment.top))
            return CGRect(x: (left + right - width) / 2, y: top, width: width, height: py(Double(segment.base)) - top)
        }

        func location(_ sample: Sample) -> CGPoint {
            if let slot = plot.boxes.firstIndex(where: { $0.series == sample.series }) {
                return CGPoint(x: px(sample.x), y: midline(slot))
            }
            if let (bin, part) = plot.bin(for: sample.index) {
                let shape = rect(bin, part)
                return CGPoint(x: shape.midX, y: shape.midY)
            }
            return CGPoint(x: px(sample.x), y: py(sample.y))
        }

        func hit(_ point: CGPoint) -> Int? {
            guard box.contains(point) else { return nil }
            if plot.kind == .histogram {
                for bin in plot.bins {
                    for part in bin.segments where rect(bin, part).contains(point) { return part.rows.first }
                }
                return nil
            }
            var nearest: Int?
            var distance: CGFloat = plot.kind == .scatter ? 18 * 18 : .infinity
            for sample in plot.samples {
                let location = location(sample)
                guard box.contains(location) else { continue }
                let dx = point.x - location.x, dy = point.y - location.y
                if plot.kind == .boxPlot && abs(dy) > box.height / CGFloat(plot.boxes.count) / 2 { continue }
                let d = dx * dx + dy * dy
                if d < distance { nearest = sample.index; distance = d }
            }
            return nearest
        }
    }
}
