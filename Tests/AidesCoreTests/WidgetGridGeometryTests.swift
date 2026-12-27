import AidesCore
import CoreGraphics
import Foundation
import Testing

struct WidgetGridGeometryTests {
    @Test func pixelAlignedOuterEdgesAndMinimumWidth() {
        let preview = WidgetGridGeometry(width: 384)
        #expect(preview.size(for: .small) == CGSize(width: 184, height: 184))
        #expect(preview.size(for: .medium) == CGSize(width: 384, height: 184))
        #expect(preview.size(for: .large) == CGSize(width: 384, height: 384))
        #expect(WidgetGridGeometry(width: 200).width == preview.width)
        #expect(WidgetGridGeometry(width: 783.5, scale: 2).columns == 3)
        #expect(WidgetGridGeometry(width: 784).columns == 4)
        for scale in [CGFloat(1), 2] {
            for width in [CGFloat(180), 384, 785.5, 787, 1042.75, 2000.25] {
                let geometry = WidgetGridGeometry(width: width, scale: scale)
                let last = geometry.frame(at: .init(row: 1, column: 1), size: .small)
                let large = geometry.frame(at: .init(row: 0, column: 0), size: .large)
                #expect(large.maxX == last.maxX)
                #expect(large.maxY == last.maxY)
                #expect(large.maxY == geometry.height(rows: 2))
                #expect(large.minX == geometry.inset)
                #expect(geometry.height(rows: 0) == 0)
                #expect(geometry.cell >= 184)
                for value in [last.minX, last.minY, last.width, last.height, large.width, large.height] {
                    #expect(value * scale == (value * scale).rounded())
                }
            }
        }
    }

    @Test func nearestSnapHonorsGrabOriginAndHasIndependentAxisHysteresis() {
        let g = WidgetGridGeometry(width: 786)
        let anchor = WidgetGridPosition(row: 0, column: 0)
        #expect(g.inset == 1)
        #expect(g.snapped(origin: .init(x: 109, y: 108), size: .small, previous: anchor) == anchor)
        let next = g.snapped(origin: .init(x: 110, y: 101), size: .small, previous: anchor)
        #expect(next == WidgetGridPosition(row: 0, column: 1))
        #expect(g.snapped(origin: .init(x: 94, y: 0), size: .small, previous: next) == next)
        #expect(g.snapped(origin: .init(x: 92, y: 0), size: .small, previous: next) == anchor)
        let edge = g.snapped(origin: .init(x: 9999, y: 9999999), size: .large)
        #expect(edge == WidgetGridPosition(row: WidgetGrid.maxRows - 2, column: 2))
        let invalid = CGPoint(x: CGFloat.nan, y: CGFloat.infinity)
        #expect(g.snapped(origin: invalid, size: .large, previous: next) == next)
        #expect(WidgetGridGeometry(width: .infinity, scale: .nan).columns == 2)
    }
}
