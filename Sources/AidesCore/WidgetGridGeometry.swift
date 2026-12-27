import Foundation

/// Shared by presentation samples and live layouts. Calculate in physical
/// pixels once, including horizontal centering, to align adjacent outer edges.
public struct WidgetGridGeometry: Equatable, Sendable {
    public let columns: Int
    public let cell: CGFloat
    public let gap: CGFloat
    public let width: CGFloat
    public let inset: CGFloat
    public var pitch: CGFloat { cell + gap }

    /// Width is the usable content width after the container's outside padding.
    /// A narrow viewport scrolls horizontally without shrinking the smallest card.
    public init(width: CGFloat, scale: CGFloat = 1, minimumCell: CGFloat = 184, gap: CGFloat = 16) {
        let scale = scale.isFinite && scale >= 1 ? min(scale, 16) : 1
        let minimum = minimumCell.isFinite && minimumCell > 0 ? min(minimumCell, 16_384) : 184
        let spacing = gap.isFinite && gap >= 0 ? min(gap, 16_384) : 16
        let available = width.isFinite && width > 0 ? min(width, 1_048_576) : 0
        let pixels = (available * scale).rounded(.down)
        let smallest = (minimum * scale).rounded(.up)
        let gutter = (spacing * scale).rounded()
        let range = WidgetGrid.columnRange
        let count = min(range.upperBound, max(range.lowerBound, Int((pixels + gutter) / (smallest + gutter))))
        let gaps = CGFloat(count - 1) * gutter
        let edge = max(smallest, ((pixels - gaps) / CGFloat(count)).rounded(.down))
        let used = edge * CGFloat(count) + gaps
        columns = count
        cell = edge / scale
        self.gap = gutter / scale
        self.width = max(pixels, used) / scale
        inset = (max(0, pixels - used) / 2).rounded(.down) / scale
    }

    public func size(for size: WidgetGridSize) -> CGSize {
        CGSize(width: CGFloat(size.columns) * pitch - gap, height: CGFloat(size.rows) * pitch - gap)
    }

    public func height(rows: Int) -> CGFloat {
        guard rows > 0 else { return 0 }
        return CGFloat(min(rows, WidgetGrid.maxRows)) * pitch - gap
    }

    public func frame(at position: WidgetGridPosition, size: WidgetGridSize) -> CGRect {
        CGRect(origin: CGPoint(x: inset + CGFloat(position.column) * pitch, y: CGFloat(position.row) * pitch),
               size: self.size(for: size))
    }

    public func frame(for item: WidgetGridItem) -> CGRect? {
        guard !item.hidden, let p = item.position else { return nil }
        return frame(at: p, size: item.size)
    }

    /// The supplied origin is already in scroll-content coordinates with the
    /// pointer's grab offset removed. The caller checks the active drop region.
    public func snapped(origin: CGPoint, size: WidgetGridSize, previous: WidgetGridPosition? = nil,
                        hysteresis: CGFloat = 8) -> WidgetGridPosition {
        let band = hysteresis.isFinite ? max(0, min(hysteresis, pitch / 2)) : 0
        func index(_ value: CGFloat, _ old: Int?, _ limit: Int) -> Int {
            if let old, (0...limit).contains(old),
               !value.isFinite || abs(value - CGFloat(old) * pitch) <= pitch / 2 + band {
                return old
            }
            guard value.isFinite else { return 0 }
            return Int(max(0, min(CGFloat(limit), (value / pitch).rounded())))
        }
        return WidgetGridPosition(row: index(origin.y, previous?.row, WidgetGrid.maxRows - size.rows),
                                  column: index(origin.x - inset, previous?.column, columns - size.columns))
    }
}
