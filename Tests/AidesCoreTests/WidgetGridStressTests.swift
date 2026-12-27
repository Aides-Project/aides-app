import AidesCore
import Foundation
import Testing

struct WidgetGridStressTests {
    /// Replayable random fixture. The oracle uses individual integer cell
    /// coordinates instead of sharing any vacancy or mask logic with the core.
    private struct Sequence {
        var state: UInt64 = 7_193
        mutating func next(_ upper: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Int((state >> 32) % UInt64(upper))
        }
        mutating func size() -> WidgetGridSize {
            WidgetGridSize.allCases[next(3)]
        }
    }

    private func footprint(_ position: WidgetGridPosition, _ size: WidgetGridSize) -> Set<WidgetGridPosition> {
        var cells = Set<WidgetGridPosition>()
        for dy in 0..<size.rows {
            for dx in 0..<size.columns {
                cells.insert(.init(row: position.row + dy, column: position.column + dx))
            }
        }
        return cells
    }

    private func verify(_ grid: WidgetGrid) throws -> Set<WidgetGridPosition> {
        var cells = Set<WidgetGridPosition>()
        for item in grid.items where !item.hidden {
            guard let p = item.position,
                  (0...WidgetGrid.maxRows - item.size.rows).contains(p.row),
                  (0...grid.columns - item.size.columns).contains(p.column) else {
                Issue.record("Invalid position for \(item.id)")
                continue
            }
            let occupied = footprint(p, item.size)
            if !cells.isDisjoint(with: occupied) { Issue.record("Collision at \(p)") }
            cells.formUnion(occupied)
        }
        #expect((cells.map(\.row).max() ?? -1) + 1 == grid.rows)
        #expect(try WidgetGrid(validating: grid.items.reversed(), columns: grid.columns) == grid)
        return cells
    }

    @Test func seededSparseGridsAcrossAllWidths() throws {
        var random = Sequence()
        for columns in WidgetGrid.columnRange {
            for _ in 0..<12 {
                var input = [WidgetGridItem]()
                for index in 0..<48 {
                    let anchor = WidgetGridPosition(row: random.next(20), column: random.next(columns + 2))
                    input.append(.init(id: String(index), size: random.size(), order: random.next(8),
                                       position: anchor, hidden: random.next(5) == 0))
                }
                let size = random.size()
                input.append(.init(id: "new", size: size, hidden: true))
                let grid = try WidgetGrid(projecting: input, columns: columns)
                let taken = try verify(grid)
                let added = try grid.placing("new")
                var expected: WidgetGridPosition?
                search: for row in 0...grid.rows {
                    for column in 0...(columns - size.columns) {
                        let candidate = WidgetGridPosition(row: row, column: column)
                        if taken.isDisjoint(with: footprint(candidate, size)) {
                            expected = candidate
                            break search
                        }
                    }
                }
                #expect(added["new"]?.position == expected)
                #expect(added.items.filter { $0.id != "new" } == grid.items.filter { $0.id != "new" })
                let target = WidgetGridPosition(row: random.next(grid.rows + 2), column: random.next(columns - size.columns + 1))
                let moved = try added.moving("new", to: target)
                let replay = try WidgetGrid(projecting: input.reversed(), columns: columns)
                #expect(try replay.placing("new").moving("new", to: target) == moved)
                #expect(moved["new"]?.position == target)
                let landing = footprint(target, size)
                let retained = grid.visible.filter { landing.isDisjoint(with: footprint($0.position!, $0.size)) }
                #expect(retained.allSatisfy { moved[$0.id] == $0 })
                _ = try verify(moved)
                let resized = try moved.resizing("new", to: random.size())
                _ = try verify(resized)
                _ = try verify(resized.projected(to: 2 + random.next(15)))
            }
        }
    }

    @Test func maximumPopulationAndShiftingPackedLayouts() throws {
        let cards = (0..<WidgetGrid.maxItems).map { WidgetGridItem(id: String($0), size: .large, order: $0) }
        let grid = try WidgetGrid(projecting: cards, columns: 2)
        #expect(grid.rows == WidgetGrid.maxItems * 2)
        #expect(try verify(grid).count == WidgetGrid.maxCells)
        let moved = try grid.moving("0", to: .init(row: 1023, column: 0))
        #expect(try verify(moved).count == WidgetGrid.maxCells)
        #expect(moved.rows == grid.rows + 2)
        let wide = try moved.projected(to: 16)
        #expect(wide.items == moved.items)
        #expect(try wide.projected(to: 2) == moved)
    }

    /// Pure CPU samples only. Includes colliding and empty targets, never
    /// mutating the pointer-down snapshot. UI frame timing is a separate test.
    @Test func dragComputationSamples() throws {
        for count in [12, 48, 192, WidgetGrid.maxItems] {
            let items = (0..<count).map {
                WidgetGridItem(id: String($0), size: WidgetGridSize.allCases[$0 % 3], order: $0)
            }
            let snapshot = try WidgetGrid(projecting: items, columns: 4)
            var elapsed = [UInt64]()
            var completed = 0
            var random = Sequence()
            for index in 0..<1_000 {
                let item = items[index % count]
                let position = WidgetGridPosition(row: random.next(snapshot.rows + 1),
                                                  column: random.next(5 - item.size.columns))
                let start = DispatchTime.now().uptimeNanoseconds
                let result = try snapshot.moving(item.id, to: position)
                elapsed.append(DispatchTime.now().uptimeNanoseconds - start)
                if result[item.id]?.position == position { completed += 1 }
            }
            elapsed.sort()
            #expect(completed == elapsed.count)
            print("WidgetGrid count=\(count) n=\(completed) move_ns p95=\(elapsed[949]) p99=\(elapsed[989]) max=\(elapsed[999])")
        }
    }
}
