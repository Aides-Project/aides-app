import AidesCore
import Foundation

/// Sample order is part of the wire format. In particular, a parametric curve
/// can reverse direction or cross itself. Never sort by x or interpolate gaps.
struct ChatFunctionPlot {
    struct Sample {
        let index: Int
        let coordinate: CGPoint
        let startsRun: Bool
    }

    let series: [[Sample]]
    let center: CGPoint
    let span: CGSize
    let equalScale: Bool
    let breakCount: Int
    /// These are the actual samples after series filtering, before padding
    /// or zoom. A parametric series carries coordinates, not its parameter.
    let sampledX, sampledY: ClosedRange<CGFloat>

    init?(chart: ChatChart, visibleIndices: [Int]) {
        guard chart.kind == .function || chart.kind == .parametric else { return nil }
        var keys = [String?: Int]()
        var groups = [[Sample]]()
        var gaps = Set<Int>()
        var breaks = 0
        var lo = CGPoint(x: Double.infinity, y: Double.infinity)
        var hi = CGPoint(x: -Double.infinity, y: -Double.infinity)
        let visible = Set(visibleIndices)
        for (index, point) in chart.points.enumerated() {
            let key = keys[point.series] ?? groups.count
            if key == groups.count {
                keys[point.series] = key
                groups.append([])
            }
            guard visible.contains(index), let x = point.x, let y = point.y else {
                gaps.insert(key)
                continue
            }
            let gap = gaps.remove(key) != nil
            let move = groups[key].isEmpty || gap || point.move == true
            if move && !groups[key].isEmpty { breaks += 1 }
            groups[key].append(Sample(index: index, coordinate: CGPoint(x: x, y: y), startsRun: move))
            lo.x = min(lo.x, x)
            hi.x = max(hi.x, x)
            lo.y = min(lo.y, y)
            hi.y = max(hi.y, y)
        }
        guard lo.x.isFinite else { return nil }
        sampledX = lo.x...hi.x
        sampledY = lo.y...hi.y
        series = groups
        breakCount = breaks
        center = CGPoint(x: (lo.x + hi.x) / 2, y: (lo.y + hi.y) / 2)
        equalScale = chart.kind == .parametric
        // Preserve the precision of short spans even at large offsets and
        // reserve enough representable coordinates for ticks at 8x zoom.
        func extent(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
            let width = a == b && chart.kind != .parametric ? 2 : (b - a) * 1.1
            return max(width, 64 * max(a.ulp, b.ulp), 1e-300)
        }
        span = lo == hi ? CGSize(width: 2, height: 2)
            : CGSize(width: extent(lo.x, hi.x), height: extent(lo.y, hi.y))
    }

    /// Offset is measured in fractions of the unzoomed plot, independent
    /// of the window's pixel dimensions. Drag right to move the graph right.
    struct Viewport {
        let box: CGRect
        let zoom: CGFloat
        let x, y: ClosedRange<CGFloat>
        let pan: CGSize

        init(plot: ChatFunctionPlot, box: CGRect, zoom: Double, pan: CGSize) {
            self.box = box
            self.zoom = min(8, max(1, zoom))
            self.pan = Self.bounded(pan)
            var size = plot.span
            if plot.equalScale {
                let scale = max(size.width / box.width, size.height / box.height)
                size = CGSize(width: scale * box.width, height: scale * box.height)
            }
            let cx = plot.center.x - self.pan.width * size.width
            let cy = plot.center.y + self.pan.height * size.height
            let dx = size.width / (2 * self.zoom)
            let dy = size.height / (2 * self.zoom)
            x = (cx - dx)...(cx + dx)
            y = (cy - dy)...(cy + dy)
        }

        private static func bounded(_ offset: CGSize) -> CGSize {
            CGSize(width: min(0.5, max(-0.5, offset.width)), height: min(0.5, max(-0.5, offset.height)))
        }

        func dragged(by delta: CGSize) -> CGSize {
            Self.bounded(CGSize(width: pan.width + delta.width / (box.width * zoom),
                                height: pan.height + delta.height / (box.height * zoom)))
        }

        func project(_ point: CGPoint) -> CGPoint {
            CGPoint(x: (point.x - x.lowerBound) / (x.upperBound - x.lowerBound),
                    y: (y.upperBound - point.y) / (y.upperBound - y.lowerBound))
        }

        func screen(_ normalized: CGPoint) -> CGPoint {
            CGPoint(x: box.minX + normalized.x * box.width, y: box.minY + normalized.y * box.height)
        }

        func nearest(in plot: ChatFunctionPlot, to location: CGPoint, radius: CGFloat = 18) -> Int? {
            var best: Int?
            var distance = radius * radius
            for samples in plot.series {
                for sample in samples {
                    let p = screen(project(sample.coordinate))
                    guard box.contains(p) else { continue }
                    let dx = location.x - p.x, dy = location.y - p.y
                    let squared = dx * dx + dy * dy
                    if squared < distance {
                        best = sample.index
                        distance = squared
                    }
                }
            }
            return best
        }
    }
}
