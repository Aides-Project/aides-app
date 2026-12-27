import AidesCore
import CoreGraphics
import Testing
@testable import AidesDesktop

struct WidgetDragResidentsTests {
    private let geometry = WidgetGridGeometry(width: 784)
    private let top = CGRect(x: 0, y: 0, width: 784, height: 384)

    private func sample() throws -> WidgetGrid {
        var cards = (0..<240).map { WidgetGridItem(id: String($0), size: .small, order: $0) }
        cards.append(WidgetGridItem(id: "hidden", size: .large, hidden: true))
        return try WidgetGrid(projecting: cards, columns: 4)
    }

    @Test func edgeScrollCannotActivateTheBufferOrReactivateReleasedRows() throws {
        let grid = try sample()
        var live = WidgetDragResidents(grid: grid, geometry: geometry, viewport: top)
        #expect(live.count == 8 && live.contains("7"))
        #expect(!live.contains("8") && !live.contains("hidden"))
        live = live.retainingVisible(in: grid, geometry: geometry, viewport: top.offsetBy(dx: 0, dy: 200))
        #expect(live.count == 4 && live.contains("4") && !live.contains("8"))
        live = live.retainingVisible(in: grid, geometry: geometry, viewport: top)
        #expect(live.count == 4 && !live.contains("0"))
        for row in 2..<60 {
            let rect = top.offsetBy(dx: 0, dy: CGFloat(row) * geometry.pitch)
            live = live.retainingVisible(in: grid, geometry: geometry, viewport: rect)
            #expect(live.count == 0)
        }
        #expect(WidgetDragResidents(grid: grid, geometry: geometry, viewport: top).count == 8)
    }

    @Test func swapAcrossViewportAndBackNeverMountsAnotherLiveCard() throws {
        let grid = try sample()
        let moved = try grid.moving("0", to: .init(row: 2, column: 0))
        let live = WidgetDragResidents(grid: grid, geometry: geometry, viewport: top)
        let swapped = live.retainingVisible(in: moved, geometry: geometry, viewport: top)
        #expect(swapped.count == 7 && !swapped.contains("0") && !swapped.contains("8"))
        let returned = swapped.retainingVisible(in: grid, geometry: geometry, viewport: top)
        #expect(returned.count == 7 && !returned.contains("0"))
        let revoked = try grid.hiding("1")
        #expect(!returned.retainingVisible(in: revoked, geometry: geometry, viewport: top).contains("1"))
    }

    @Test func horizontalClippingAndPartialRowsRespectEachFullFootprint() throws {
        let grid = try WidgetGrid(projecting: [
            .init(id: "a", size: .large), .init(id: "b", size: .medium), .init(id: "c", size: .medium)
        ], columns: 4)
        let narrow = CGRect(x: 0, y: 180, width: 402, height: 184)
        let live = WidgetDragResidents(grid: grid, geometry: geometry, viewport: narrow)
        #expect(live.count == 1 && live.contains("a"))
        let otherHalf = narrow.offsetBy(dx: 382, dy: 0)
        #expect(live.retainingVisible(in: grid, geometry: geometry, viewport: otherHalf).count == 0)
    }
}
