import AidesCore
import Foundation
import Testing

struct WidgetGridTests {
    typealias Position = WidgetGridPosition
    typealias Item = WidgetGridItem

    @Test func threeSizesAndHistoricalFallbacks() {
        #expect(WidgetGridSize.allCases.map(\.rawValue) == ["small", "medium", "large"])
        #expect(WidgetGridSize.allCases.map(\.area) == [1, 2, 4])
        #expect(WidgetGridSize(rawValue: "2x1") == nil)
        #expect(WidgetGridSize.resolved(nil, "old", "small", "large") == .small)
        #expect(WidgetGridSize.resolved(nil, "old", nil) == .medium)
    }

    @Test func firstCompleteVacancyAndRestoringAHiddenInstance() throws {
        let initial = try WidgetGrid(projecting: [
            Item(id: "a", size: .small, position: .init(row: 0, column: 0)),
            Item(id: "b", size: .small, position: .init(row: 0, column: 2)),
            Item(id: "c", size: .medium, hidden: true),
            Item(id: "d", size: .small, hidden: true)
        ], columns: 4)
        let placed = try initial.placing("c").placing("d")
        #expect(placed["c"]?.position == Position(row: 1, column: 0))
        #expect(placed["d"]?.position == Position(row: 0, column: 1))
        #expect(placed.visible.map(\.id) == ["a", "d", "b", "c"])
        #expect(try placed.placing("c") == placed)
        let hidden = try placed.hiding("c")
        #expect(hidden.rows == 1)
        #expect(try hidden.placing("c") == placed)
        let moved = try hidden.moving("d", to: .init(row: 1, column: 0))
        let shown = try moved.placing("c")
        #expect(shown["d"] == moved["d"])
        #expect(shown["c"]?.position == Position(row: 1, column: 1))
        #expect(try initial.hiding("a").hiding("b").rows == 0)
    }

    @Test func projectionProtectsLaterAnchorsAndRepairsOnlyDisplacedItems() throws {
        let input = [
            Item(id: "b", size: .medium, order: 0, position: .init(row: 0, column: 2)),
            Item(id: "c", size: .small, order: 2, position: .init(row: 1, column: 0)),
            Item(id: "d", size: .small, order: 1, position: .init(row: 0, column: 0)),
            Item(id: "a", size: .small, order: 0),
            Item(id: "e", size: .large, position: .init(row: .max, column: .min)),
            Item(id: "f", size: .small, position: .init(row: 1, column: 0)),
            Item(id: "g", size: .medium, position: .init(row: 0, column: 2), hidden: true)
        ]
        let wide = try WidgetGrid(projecting: input, columns: 4)
        #expect(wide.items.map(\.id) == ["a", "b", "d", "c", "e", "f", "g"])
        #expect(wide["a"]?.position == Position(row: 0, column: 1))
        #expect(wide["c"]?.position == Position(row: 1, column: 0))
        #expect(wide["f"]?.position == Position(row: 1, column: 3))
        #expect(try WidgetGrid(projecting: input.reversed(), columns: 4) == wide)
        #expect(try WidgetGrid(validating: wide.items, columns: 4) == wide)
        let narrow = try wide.projected(to: 2)
        #expect(narrow["d"] == wide["d"])
        #expect(narrow["c"] == wide["c"])
        #expect(narrow["b"]?.position == Position(row: 2, column: 0))
        #expect(narrow["g"]?.position == nil)
        #expect(try wide.projected(to: 4) == wide)
        #expect(wide["g"]?.position == Position(row: 0, column: 2))
    }

    @Test func swapAndResizeNeverRepackUnaffectedNeighbors() throws {
        let layout = try WidgetGrid(validating: [
            Item(id: "a", size: .medium, position: .init(row: 0, column: 0)),
            Item(id: "b", size: .small, position: .init(row: 1, column: 2)),
            Item(id: "c", size: .small, position: .init(row: 1, column: 0)),
            Item(id: "d", size: .small, position: .init(row: 1, column: 3))
        ], columns: 4)
        let swapped = try layout.moving("a", to: .init(row: 1, column: 1))
        #expect(swapped["b"]?.position == Position(row: 0, column: 0))
        #expect(swapped["c"] == layout["c"])
        #expect(swapped["d"] == layout["d"])
        let resized = try layout.resizing("a", to: .large)
        #expect(resized["a"]?.position == Position(row: 2, column: 0))
        #expect(resized["b"] == layout["b"])
        #expect(resized["c"] == layout["c"])
        #expect(resized["d"] == layout["d"])
        let narrower = try layout.resizing("a", to: .small)
        #expect(narrower["a"]?.position == layout["a"]?.position)
        #expect(try narrower.resizing("a", to: .medium) == layout)
    }

    @Test func multiCollisionPrioritizesReleasedOriginThenNearestByRowAndColumn() throws {
        let layout = try WidgetGrid(validating: [
            Item(id: "a", size: .large, position: .init(row: 3, column: 2)),
            Item(id: "d", size: .small, position: .init(row: 1, column: 1)),
            Item(id: "c", size: .small, position: .init(row: 1, column: 2)),
            Item(id: "b", size: .medium, position: .init(row: 2, column: 1)),
            Item(id: "e", size: .small, position: .init(row: 3, column: 0))
        ], columns: 4)
        let moved = try layout.moving("a", to: .init(row: 1, column: 1))
        #expect(moved["d"]?.position == Position(row: 3, column: 2))
        #expect(moved["c"]?.position == Position(row: 0, column: 2))
        #expect(moved["b"]?.position == Position(row: 4, column: 1))
        #expect(moved["e"] == layout["e"])
        #expect(try WidgetGrid(validating: moved.items, columns: 4) == moved)
        #expect(try layout.moving("a", to: .init(row: 3, column: 2)) == layout)
    }

    @Test func strictSubmissionRejectsOversizedOrMalformedInputWithoutArithmeticTraps() throws {
        let anchor = Position(row: 0, column: 0)
        let card = Item(id: "a", size: .large, position: anchor)
        for columns in [Int.min, -1, 0, 1, 17, Int.max] {
            #expect(throws: WidgetGrid.Failure.invalidColumns) { try WidgetGrid(projecting: [], columns: columns) }
        }
        let grid = try WidgetGrid(validating: [card], columns: 16)
        for p in [Position(row: .max, column: .max), Position(row: .min, column: .min),
                  Position(row: 0, column: 15), Position(row: 4095, column: 0)] {
            #expect(throws: WidgetGrid.Failure.invalidPosition) {
                try WidgetGrid(validating: [Item(id: "a", size: .large, position: p)], columns: 16)
            }
            #expect(throws: WidgetGrid.Failure.invalidPosition) { try grid.moving("a", to: p) }
        }
        #expect(throws: WidgetGrid.Failure.invalidPosition) {
            try WidgetGrid(validating: [Item(id: "b", size: .small)], columns: 4)
        }
        #expect(throws: WidgetGrid.Failure.overlap) {
            try WidgetGrid(validating: [card, Item(id: "b", size: .small, position: .init(row: 1, column: 1))], columns: 4)
        }
        #expect(throws: WidgetGrid.Failure.invalidIdentity) { try WidgetGrid(projecting: [card, card], columns: 2) }
        #expect(throws: WidgetGrid.Failure.capacity) {
            try WidgetGrid(projecting: Array(repeating: card, count: WidgetGrid.maxItems + 1), columns: 4)
        }
        #expect(throws: WidgetGrid.Failure.unavailable) { try grid.hiding("unregistered") }
        #expect(throws: WidgetGrid.Failure.unavailable) { try grid.hiding("a").moving("a", to: anchor) }
        let edge = try grid.moving("a", to: .init(row: 4094, column: 14))
        #expect(edge.rows == WidgetGrid.maxRows)
        #expect(try edge.hiding("a").rows == 0)
    }
}
