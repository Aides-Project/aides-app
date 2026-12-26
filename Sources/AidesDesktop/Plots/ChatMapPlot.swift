import AidesCore
import Foundation

/// Offline equirectangular projection of the supplied coordinates. The seam
/// falls in the largest empty longitude interval, including for Pacific trips.
struct ChatMapPlot {
    struct Pin {
        let index: Int
        let series: Int
        let coordinate: MapPoint
        let name: String
        let longitude: Double
    }

    let groups: [[Pin]]
    let pins: [Pin]
    let center: CGPoint
    let span: CGSize
    let seam: Double

    init?(chart: ChatChart, visibleIndices: [Int]) {
        guard chart.kind == .map || chart.kind == .route,
              !visibleIndices.isEmpty, visibleIndices.allSatisfy(chart.points.indices.contains),
              visibleIndices == visibleIndices.sorted(), Set(visibleIndices).count == visibleIndices.count
        else { return nil }
        var keys = [String?: Int]()
        let series = chart.points.map { point in
            if let id = keys[point.series] { return id }
            let id = keys.count
            keys[point.series] = id
            return id
        }
        let selected = Set(visibleIndices.map { series[$0] })
        // A partial series would invent legs across omitted stops.
        guard series.filter(selected.contains).count == visibleIndices.count else { return nil }
        let degrees = visibleIndices.compactMap { chart.points[$0].longitude }.sorted()
        guard let first = degrees.first, let last = degrees.last else { return nil }
        var gap = first + 360 - last
        var start = first - gap / 2
        for (a, b) in zip(degrees, degrees.dropFirst()) where b - a > gap {
            gap = b - a
            start = (a + b) / 2
        }
        seam = start
        var rows: [Pin] = []
        var groups = Array(repeating: [Pin](), count: keys.count)
        for index in visibleIndices {
            let point = chart.points[index]
            guard let label = point.label, let lat = point.latitude, let lon = point.longitude,
                  let coordinate = MapPoint(latitude: lat, longitude: lon) else { return nil }
            let pin = Pin(index: index, series: series[index], coordinate: coordinate, name: label,
                          longitude: lon < start ? lon + 360 : lon)
            rows.append(pin)
            groups[pin.series].append(pin)
        }
        self.pins = rows
        self.groups = groups
        let latitudes = rows.map(\.coordinate.latitude)
        guard let south = latitudes.min(), let north = latitudes.max() else { return nil }
        center = CGPoint(x: start + 180, y: (north + south) / 2)
        span = CGSize(width: max(0.0001, 360 - gap), height: max(0.0001, north - south))
    }

    /// Draw the shorter longitudinal arc. If a leg crosses the seam of a
    /// wide multi-stop itinerary, split it at the two edges of the map.
    func segments(from a: Pin, to b: Pin) -> [(CGPoint, CGPoint)] {
        let p = CGPoint(x: a.longitude, y: a.coordinate.latitude)
        let q = CGPoint(x: b.longitude, y: b.coordinate.latitude)
        let dx = q.x - p.x
        guard abs(dx) > 180 else { return [(p, q)] }
        let shift = dx > 0 ? -360.0 : 360.0
        let edge = dx > 0 ? seam : seam + 360
        let latitude = p.y + (q.y - p.y) * (edge - p.x) / (dx + shift)
        return [(p, CGPoint(x: edge, y: latitude)), (CGPoint(x: edge - shift, y: latitude), q)]
    }

    struct Viewport {
        let box: CGRect
        let center: CGPoint
        let zoom: Double
        let scale: CGSize
        let limits: CGSize

        init(plot: ChatMapPlot, box: CGRect, zoom: Double, pan: CGSize) {
            self.box = box
            self.zoom = min(8, max(1, zoom))
            // Use a standard parallel close to the visible latitudes. Retain
            // longitude separation for polar locations.
            let ratio = max(0.05, cos(plot.center.y * .pi / 180))
            let scale = min(max(1, box.width - 36) / (plot.span.width * ratio),
                            max(1, box.height - 36) / plot.span.height) * self.zoom
            self.scale = CGSize(width: scale * ratio, height: scale)
            limits = CGSize(width: plot.span.width / 2, height: plot.span.height / 2)
            center = CGPoint(x: plot.center.x - min(limits.width, max(-limits.width, pan.width)),
                             y: plot.center.y + min(limits.height, max(-limits.height, pan.height)))
        }

        func dragged(_ delta: CGSize, plot: ChatMapPlot) -> CGSize {
            let x = plot.center.x - center.x + delta.width / scale.width
            let y = center.y - plot.center.y + delta.height / scale.height
            return CGSize(width: min(limits.width, max(-limits.width, x)),
                          height: min(limits.height, max(-limits.height, y)))
        }

        func screen(_ p: CGPoint) -> CGPoint {
            CGPoint(x: box.midX + (p.x - center.x) * scale.width,
                    y: box.midY - (p.y - center.y) * scale.height)
        }

        func position(_ pin: Pin) -> CGPoint {
            screen(CGPoint(x: pin.longitude, y: pin.coordinate.latitude))
        }

        func nearest(_ location: CGPoint, in plot: ChatMapPlot) -> Int? {
            guard box.contains(location) else { return nil }
            var best: Int?
            var distance = 18.0
            for pin in plot.pins {
                let p = position(pin)
                guard box.contains(p) else { continue }
                let d = hypot(location.x - p.x, location.y - p.y)
                if d < distance { distance = d; best = pin.index }
            }
            return best
        }
    }
}
