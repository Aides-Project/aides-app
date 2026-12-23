import AidesCore
import Foundation

struct PlotViewport: Equatable {
    let x, y: ClosedRange<Double>

    init(_ data: PlotData) {
        let points = data.series.flatMap(\.points) + data.intersections
        func extent(_ key: KeyPath<PlotData.Point, Double>) -> ClosedRange<Double> {
            let values = points.map { $0[keyPath: key] }
            let low = values.min() ?? 0, high = values.max() ?? 0
            let pad = high - low < 1e-9 ? max(1, abs(low) * 0.05) : (high - low) * 0.05
            return max(-1e12,low - pad)...min(1e12,high + pad)
        }
        x = data.xRange ?? extent(\.x)
        y = data.yRange ?? extent(\.y)
    }

    init?(_ left: Double, _ right: Double, _ bottom: Double, _ top: Double) {
        guard [left,right,bottom,top].allSatisfy({ $0.isFinite && abs($0) <= 1e12 }),
              right - left >= 1e-9, top - bottom >= 1e-9 else { return nil }
        x = left...right
        y = bottom...top
    }

    func zoom(_ factor: Double) -> Self? {
        func inset(_ range: ClosedRange<Double>) -> Double {
            (range.upperBound - range.lowerBound) * (1 - factor) / 2
        }
        guard let next = Self(x.lowerBound + inset(x), x.upperBound - inset(x),
                              y.lowerBound + inset(y), y.upperBound - inset(y)),
              next.x != x, next.y != y else { return nil }
        return next
    }

    // A narrow zoom near a large offset can make all five tick labels
    // identical at a fixed precision. Keep the shortest distinct labels.
    static func labels(_ values: [Double], minimum: Int) -> [String] {
        let count = Set(values).count
        for precision in minimum...16 {
            let labels = values.map { String(format:"%.*g",Int32(precision),$0) }
            if Set(labels).count == count { return labels }
        }
        return values.map { String($0) }
    }

    static func ticks(_ axis: ClosedRange<Double>) -> [String] {
        let values = (0...4).map { i in
            i == 4 ? axis.upperBound : axis.lowerBound + (axis.upperBound - axis.lowerBound) * Double(i)/4
        }
        var result = labels(values,minimum:5)
        // Near the floating point limit there can be fewer than five
        // representable coordinates. Preserve both endpoints.
        for i in 1...3 where values[i] == values[i-1] || values[i] == values[4] { result[i] = "" }
        return result
    }

    func contains(_ point: PlotData.Point) -> Bool { x.contains(point.x) && y.contains(point.y) }

    func markerCount(_ data: PlotData) -> String {
        let visible = data.intersections.filter(contains).count
        let total = data.intersections.count
        return visible == total ? String(total) : "\(visible) / \(total)"
    }

    var values: [Double] { [x.lowerBound,x.upperBound,y.lowerBound,y.upperBound] }

    func project(_ point: PlotData.Point) -> CGPoint {
        CGPoint(x:(point.x - x.lowerBound) / (x.upperBound - x.lowerBound),
                y:(y.upperBound - point.y) / (y.upperBound - y.lowerBound))
    }

    /// Bound all geometry *before* sending a path to Core Graphics. Clipping
    /// alone would leave an unbounded amount of off-screen dash tessellation.
    static func clipped(_ a: CGPoint, _ b: CGPoint) -> (CGPoint, CGPoint)? {
        var start: CGFloat = 0, end: CGFloat = 1
        let dx = b.x - a.x, dy = b.y - a.y
        for (p,q) in [(-dx,a.x),(dx,1-a.x),(-dy,a.y),(dy,1-a.y)] {
            if p == 0 {
                if q < 0 { return nil }
            } else if p < 0 {
                start = max(start, q/p)
            } else {
                end = min(end, q/p)
            }
        }
        guard start <= end else { return nil }
        func at(_ t: CGFloat) -> CGPoint {
            CGPoint(x:min(1,max(0,a.x.addingProduct(t,dx))), y:min(1,max(0,a.y.addingProduct(t,dy))))
        }
        return (at(start), at(end))
    }
}

struct PlotRow: Identifiable {
    let id: Int
    let series: String
    let point: PlotData.Point
    let marker: Bool

    static func rows(_ data: PlotData, intersections: String) -> [Self] {
        var result = [Self]()
        for point in data.intersections {
            result.append(Self(id:result.count,series:intersections,point:point,marker:true))
        }
        for item in data.series {
            for point in item.points {
                result.append(Self(id:result.count,series:item.name,point:point,marker:false))
            }
        }
        return result
    }
}
