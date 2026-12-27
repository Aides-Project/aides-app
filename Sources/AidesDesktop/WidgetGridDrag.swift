import AidesCore
import CoreGraphics
import Foundation

/// A single press. Positions in the event stream are viewport-relative, while
/// both the immutable snapshot and every candidate are in content coordinates.
struct WidgetGridDrag {
    let initial: WidgetGrid
    let geometry: WidgetGridGeometry
    let token: UUID
    let item: WidgetGridItem
    let source: CGRect
    let rows: Int
    private let start: CGPoint
    private let grab: CGPoint
    private(set) var pointer: CGPoint
    private(set) var target: WidgetGridPosition
    private(set) var preview: WidgetGrid
    private(set) var lifted = false

    init?(grid: WidgetGrid, geometry: WidgetGridGeometry, token: UUID, press: CGPoint, viewport: CGRect) {
        guard geometry.columns == grid.columns, CGRect(origin: .zero, size: viewport.size).contains(press) else { return nil }
        let point = CGPoint(x: press.x + viewport.minX, y: press.y + viewport.minY)
        guard let item = grid.items.first(where: { geometry.frame(for: $0)?.contains(point) == true }),
              let frame = geometry.frame(for: item), let position = item.position else { return nil }
        initial = grid
        preview = grid
        self.token = token
        self.geometry = geometry
        self.item = item
        source = frame
        // A short dashboard can have several fully visible vacant rows.
        // Include them plus one landing row beyond existing content, but
        // never extend this limit again as the mouse holds the lower edge.
        let available = min(CGFloat(WidgetGrid.maxRows), (viewport.height + geometry.gap) / geometry.pitch)
        rows = min(WidgetGrid.maxRows, max(grid.rows + item.size.rows, Int(available)))
        target = position
        start = press
        pointer = press
        grab = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
    }

    var origin: CGPoint { CGPoint(x: pointer.x - grab.x, y: pointer.y - grab.y) }
    var destination: CGRect { geometry.frame(at: target, size: item.size) }
    var moved: Bool { lifted && item.position != target }

    enum Change: Equatable { case waiting, tracking, preview, cancel }

    mutating func track(_ point: CGPoint, in viewport: CGRect) -> Change {
        guard CGRect(origin: .zero, size: viewport.size).contains(point) else { return .cancel }
        pointer = point
        let first = !lifted
        if first {
            guard hypot(point.x - start.x, point.y - start.y) >= 5 else { return .waiting }
            lifted = true
        }
        let location = CGPoint(x: origin.x + viewport.minX, y: origin.y + viewport.minY)
        var next = geometry.snapped(origin: location, size: item.size, previous: target)
        next.row = min(rows - item.size.rows, next.row)
        guard next != target else { return first ? .preview : .tracking }
        guard let projected = try? initial.moving(item.id, to: next) else { return .cancel }
        target = next
        preview = projected
        return .preview
    }

    /// Quadratic edge acceleration in points per second. Match both the
    /// vertical scroll and a two-column grid wider than its narrow window.
    func nextScroll(_ viewport: CGRect, elapsed: TimeInterval) -> CGPoint? {
        guard lifted, CGRect(origin: .zero, size: viewport.size).contains(pointer) else { return nil }
        func shift(_ value: CGFloat, _ start: CGFloat, _ length: CGFloat, _ extent: CGFloat) -> CGFloat {
            let edge = min(56, length / 4)
            guard length > 0, length < extent else { return 0 }
            let pressure = max(0, 1 - min(value, length - value) / edge)
            let delta = pressure * pressure * 800 * max(0, min(0.05, elapsed))
            return max(0, min(extent - length, start + (value < edge ? -delta : delta)))
        }
        let next = CGPoint(x: shift(pointer.x, viewport.minX, viewport.width, geometry.width),
                           y: shift(pointer.y, viewport.minY, viewport.height, geometry.height(rows: rows)))
        return viewport.origin == next ? nil : next
    }
}

extension WidgetGridGeometry {
    /// Only changing a row boundary invalidates the card collection. Include
    /// large cards starting above the buffer by intersecting their full span.
    func bufferedRows(in viewport: CGRect) -> Range<Int> {
        let first = max(0, Int(floor(viewport.minY / pitch)) - 1)
        let last = max(first, Int(ceil(viewport.maxY / pitch)) + 1)
        return first..<last
    }

    func reveal(_ target: WidgetGridPosition, size: WidgetGridSize, in viewport: CGRect) -> CGPoint {
        let rect = frame(at: target, size: size)
        return CGPoint(x: min(rect.minX, max(viewport.minX, rect.maxX - viewport.width)),
                       y: min(rect.minY, max(viewport.minY, rect.maxY - viewport.height)))
    }
}
