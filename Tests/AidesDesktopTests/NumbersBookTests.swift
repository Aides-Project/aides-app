import AidesCore
import Testing
@testable import AidesDesktop

struct NumbersBookTests {
    private let table = NumbersTable(rows: 5, columns: 2, headerRows: 1, footerRows: 1, headerColumns: 1, filtered: false)

    @Test func headerFootersFiltersAndSelectionBoundsAreEnforced() throws {
        try table.requireSort(NumbersRange("A2:B4"), column: 2)
        for range in ["A1:B4", "B2:B4", "A2:B5", "A2:A4", "A2:C4", "A3:B4"] {
            #expect(throws: AppleFailure.unauthorized) { try table.requireSort(NumbersRange(range), column: 2) }
        }
        let filtered = NumbersTable(rows: 5, columns: 2, headerRows: 1, footerRows: 1, headerColumns: 1, filtered: true)
        #expect(throws: AppleFailure.unsupported) { try filtered.require(NumbersRange("A1")) }
        #expect(throws: AppleFailure.invalid) { try table.changing(.row, index: 5, edit: .remove) }
        #expect(throws: AppleFailure.invalid) { try table.changing(.row, index: 1, edit: .rowBelow) }
        #expect(throws: AppleFailure.invalid) { try table.changing(.column, index: 2, edit: .remove) }
        #expect(try table.changing(.row, index: 3, edit: .remove).rows == 4)
        #expect(try table.changing(.column, index: 2, edit: .columnAfter).columns == 3)
    }

    @Test func sortedRowsRetainTheirAssociationsAndMultiplicity() throws {
        let selection = try NumbersSelection(sheet: "预算", table: "预算", range: NumbersRange("A2:B4"))
        func cells(_ numbers: [Double]) -> [NumbersCell] {
            zip(selection.range.addresses, numbers).map {
                NumbersCell(address: $0, value: .number($1), formula: "", display: String($1))
            }
        }
        let original = cells([2, 60, 1, 20, 1, 20])
        let sorted = cells([1, 20, 1, 20, 2, 60])
        try NumbersSort.verify(original, sorted, selection: selection, column: 2, ascending: true)
        try NumbersSort.verify(sorted, original, selection: selection, column: 2, ascending: false)
        var mixed = sorted
        mixed[0] = NumbersCell(address: sorted[0].address, value: .number(1), formula: "=1", display: "1")
        for altered in [mixed, cells([2, 20, 1, 20, 1, 60]), cells([1, 20, 2, 60, 2, 60]), original] {
            #expect(throws: AppleFailure.conflict) {
                try NumbersSort.verify(original, altered, selection: selection, column: 2, ascending: true)
            }
        }
    }

    @Test func duplicateNamesAndPartialMatchesCannotRetarget() throws {
        let sheet = AEObject.application.child(.sheet, .index(1))
        let sheets = [("Budget", sheet), ("Budget", sheet), ("另表", sheet)]
        #expect(throws: AppleFailure.conflict) { try NumbersBook.unique("Budget", in: sheets) }
        #expect(throws: AppleFailure.conflict) { try NumbersBook.unique("另", in: sheets) }
        #expect(try NumbersBook.unique("另表", in: sheets) == sheet)
    }
}
