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
        return Self(x.lowerBound + inset(x), x.upperBound - inset(x),
                    y.lowerBound + inset(y), y.upperBound - inset(y))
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
