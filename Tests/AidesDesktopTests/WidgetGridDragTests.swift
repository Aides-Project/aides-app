import AidesCore
import CoreGraphics
import Foundation
import Testing
@testable import AidesDesktop

struct WidgetGridDragTests {
    private let geometry = WidgetGridGeometry(width: 784)
    private let full = CGRect(x: 0, y: 0, width: 784, height: 584)

    private func fixture() throws -> WidgetGrid {
        try WidgetGrid(projecting: [
            .init(id: "a", size: .large), .init(id: "b", size: .small),
            .init(id: "c", size: .small), .init(id: "d", size: .medium),
            .init(id: "e", size: .small), .init(id: "hidden", size: .small, hidden: true)
        ], columns: geometry.columns)
    }

    @Test func thresholdGrabOffsetAndHysteresis() throws {
        let initial = try fixture()
        let viewport = full.offsetBy(dx: 0, dy: 100)
        let press = CGPoint(x: 280, y: 20)
        let token = UUID()
        var drag = try #require(WidgetGridDrag(grid: initial, geometry: geometry, token: token,
                                              press: press, viewport: viewport))
        #expect(drag.token == token)
        #expect(drag.track(CGPoint(x: 283, y: 21), in: viewport) == .waiting)
        #expect(!drag.lifted)
        #expect(drag.track(CGPoint(x: 283, y: 24), in: viewport) == .preview)
        #expect(drag.origin == CGPoint(x: 3, y: -96))
        #expect(drag.track(CGPoint(x: 388, y: 20), in: viewport) == .tracking)
        #expect(!drag.moved)
        #expect(drag.track(CGPoint(x: 389, y: 20), in: viewport) == .preview)
        #expect(drag.track(CGPoint(x: 373, y: 20), in: viewport) == .tracking)
        #expect(drag.target == WidgetGridPosition(row: 0, column: 1))
        #expect(drag.track(CGPoint(x: 371, y: 20), in: viewport) == .preview)
        #expect(!drag.moved && drag.preview == initial)
    }

    @Test func eachSwapCollisionAndVacancyUsesInitialGrid() throws {
        let initial = try fixture()
        var drag = try #require(WidgetGridDrag(grid: initial, geometry: geometry, token: UUID(),
                                              press: CGPoint(x: 40, y: 20), viewport: full))
        for (row, column) in [(0, 2), (1, 1), (2, 2), (0, 2)] {
            let point = CGPoint(x: 40 + column * 200, y: 20 + row * 200)
            #expect(drag.track(point, in: full) == .preview)
            let expected = try initial.moving("a", to: .init(row: row, column: column))
            #expect(drag.preview == expected)
            #expect(geometry.frame(for: try #require(expected["a"])) == drag.destination)
        }
        var swap = try #require(WidgetGridDrag(grid: initial, geometry: geometry, token: UUID(),
                                              press: CGPoint(x: 450, y: 20), viewport: full))
        #expect(swap.track(CGPoint(x: 650, y: 20), in: full) == .preview)
        #expect(swap.preview["c"]?.position == initial["b"]?.position)
        #expect(swap.track(CGPoint(x: 785, y: 20), in: full) == .cancel)
        #expect(swap.nextScroll(full, elapsed: 1) == nil)
        #expect(WidgetGridDrag(grid: initial, geometry: geometry, token: UUID(),
                               press: CGPoint(x: 390, y: 1), viewport: full) == nil)
    }

    @Test func edgeScrollAcceleratesStopsAndCanReachLastNewRow() throws {
        let initial = try fixture()
        var drag = try #require(WidgetGridDrag(grid: initial, geometry: geometry, token: UUID(),
                                              press: CGPoint(x: 310, y: 370), viewport: full))
        #expect(drag.nextScroll(full, elapsed: 0.01) == nil)
        _ = drag.track(CGPoint(x: 320, y: 540), in: full)
        let slow = try #require(drag.nextScroll(full, elapsed: 0.01))
        let edge = CGPoint(x: 320, y: 583)
        _ = drag.track(edge, in: full)
        let fast = try #require(drag.nextScroll(full, elapsed: 0.01))
        #expect(fast.y > slow.y && slow.y > 0)
        var bounds = full
        for _ in 0..<64 {
            guard let next = drag.nextScroll(bounds, elapsed: 0.016) else { break }
            bounds.origin = next
            _ = drag.track(edge, in: bounds)
        }
        #expect(drag.target.row == initial.rows)
        #expect(drag.nextScroll(bounds, elapsed: 0.016) == nil)
        _ = drag.track(CGPoint(x: 300, y: 1), in: bounds)
        #expect(try #require(drag.nextScroll(bounds, elapsed: 0.016)).y < bounds.minY)
        _ = drag.track(CGPoint(x: 300, y: 200), in: bounds)
        #expect(drag.nextScroll(bounds, elapsed: 0.016) == nil)
    }

    @Test func aSingleCardCanUseAllVacantRowsInATallWindow() throws {
        let grid = try WidgetGrid(projecting: [.init(id: "only", size: .small)], columns: 4)
        let tall = CGRect(x: 0, y: 0, width: 784, height: 784)
        var drag = try #require(WidgetGridDrag(grid: grid, geometry: geometry, token: UUID(),
                                              press: CGPoint(x: 92, y: 92), viewport: tall))
        #expect(drag.track(CGPoint(x: 292, y: 654), in: tall) == .preview)
        #expect(drag.target == WidgetGridPosition(row: 3, column: 1))
        #expect(drag.nextScroll(tall, elapsed: 0.016) == nil)
    }

    @Test func rowBuffer() {
        let rect = CGRect(x: 0, y: 600, width: 320, height: 384)
        #expect(geometry.bufferedRows(in: rect) == 2..<6)
    }

    @Test func firstRowFromAnyGrabPointAfterBriefOvershoot() throws {
        let tall = CGRect(x: 0, y: 0, width: 784, height: 1240)
        let initial = try WidgetGrid(validating: [
            .init(id: "large", size: .large, position: .init(row: 2, column: 1))
        ], columns: 4)
        for y in [8, 192, 376] {
            var drag = try #require(WidgetGridDrag(grid: initial, geometry: geometry, token: UUID(),
                press: CGPoint(x: 240, y: 400 + y), viewport: tall))
            #expect(drag.track(CGPoint(x: 240, y: -6), in: tall) == .cancel)
            #expect(drag.track(CGPoint(x: 240, y: y), in: tall) == .preview)
            #expect(drag.destination.minY == 0)
            #expect(drag.preview["large"]?.position == .init(row: 0, column: 1))
        }
    }
}
