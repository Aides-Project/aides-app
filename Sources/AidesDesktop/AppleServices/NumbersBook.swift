import AidesCore
import Foundation

struct NumbersTable: Equatable {
    let rows: Int
    let columns: Int
    let headerRows: Int
    let footerRows: Int
    let headerColumns: Int
    let filtered: Bool

    var lastDataRow: Int { rows - footerRows }

    func require(_ range: NumbersRange) throws {
        guard range.last.row <= rows, range.last.column <= columns else { throw AppleFailure.unauthorized }
        guard !filtered else { throw AppleFailure.unsupported }
    }

    func requireSort(_ range: NumbersRange, column: Int) throws {
        try require(range)
        guard range.first == NumbersAddress(column: 1, row: headerRows + 1),
              range.last == NumbersAddress(column: columns, row: lastDataRow),
              (1...columns).contains(column) else { throw AppleFailure.unauthorized }
    }

    func changing(_ kind: AEKind, index: Int, edit: AETableEdit) throws -> Self {
        guard !filtered else { throw AppleFailure.unsupported }
        let row = kind == .row
        let first = (row ? headerRows : headerColumns) + 1, last = row ? lastDataRow : columns
        guard index >= first, index <= last, edit != .remove || last > first else { throw AppleFailure.invalid }
        let delta = edit == .remove ? -1 : 1
        return Self(rows: rows + (row ? delta : 0), columns: columns + (row ? 0 : delta),
                    headerRows: headerRows, footerRows: footerRows, headerColumns: headerColumns, filtered: filtered)
    }

    func json(_ name: String) -> ComponentJSON {
        .object(["table": .string(name), "rows": .number(Double(rows)), "columns": .number(Double(columns)),
                 "headerRows": .number(Double(headerRows)), "footerRows": .number(Double(footerRows)),
                 "headerColumns": .number(Double(headerColumns)), "filtered": .bool(filtered)])
    }
}

/// Object references never leave one AutomationSession. Re-resolve by a
/// unique exact name after saving, since indices and IDs can change on reopen.
struct NumbersBook {
    let ae: AutomationSession
    let document: AEObject

    static func named(_ kind: AEKind, in parent: AEObject, ae: AutomationSession) throws -> [(String, AEObject)] {
        let count = try ae.count(kind, of: parent)
        guard count <= 256 else { throw AppleFailure.tooLarge }
        return try (0..<count).map { offset in
            let object = parent.child(kind, .index(offset + 1))
            let name = try ae.get(.name, of: object).text()
            guard (1...256).contains(name.utf8.count) else { throw AppleFailure.unsupported }
            return (name, object)
        }
    }

    static func unique(_ name: String, in candidates: [(String, AEObject)]) throws -> AEObject {
        let matches = candidates.filter { $0.0 == name }
        guard matches.count == 1 else { throw AppleFailure.conflict }
        return matches[0].1
    }

    func sheet(_ name: String) throws -> AEObject {
        try Self.unique(name, in: Self.named(.sheet, in: document, ae: ae))
    }

    func table(_ sheet: String, _ table: String) throws -> AEObject {
        try Self.unique(table, in: Self.named(.table, in: self.sheet(sheet), ae: ae))
    }

    func table(_ selection: NumbersSelection) throws -> AEObject {
        let target = try table(selection.sheet, selection.table)
        try dimensions(target).require(selection.range)
        return target
    }

    func dimensions(_ table: AEObject) throws -> NumbersTable {
        let size = try NumbersTable(rows: ae.get(.rowCount, of: table).int(), columns: ae.get(.columnCount, of: table).int(),
                                    headerRows: ae.get(.headerRowCount, of: table).int(),
                                    footerRows: ae.get(.footerRowCount, of: table).int(),
                                    headerColumns: ae.get(.headerColumnCount, of: table).int(),
                                    filtered: ae.get(.filtered, of: table).bool())
        guard (1...1_000_000).contains(size.rows), (1...18278).contains(size.columns),
              (0...5).contains(size.headerRows), (0...5).contains(size.headerColumns), (0...5).contains(size.footerRows),
              size.lastDataRow > size.headerRows, size.columns > size.headerColumns else { throw AppleFailure.unsupported }
        return size
    }

    func inventory() throws -> ComponentJSON {
        let sheets = try Self.named(.sheet, in: document, ae: ae)
        guard !sheets.isEmpty else { throw AppleFailure.conflict }
        var total = 0
        return .array(try sheets.map { name, sheet in
            let tables = try Self.named(.table, in: sheet, ae: ae)
            total += tables.count
            guard total <= 256 else { throw AppleFailure.tooLarge }
            let summaries = try tables.map { try dimensions($1).json($0) }
            return .object(["sheet": .string(name), "tables": .array(summaries)])
        })
    }

    func object(_ point: NumbersAddress, in table: AEObject) throws -> AEObject {
        let cell = table.child(.cell, .name(point.a1))
        guard try ae.get(.name, of: cell).text() == point.a1 else { throw AppleFailure.conflict }
        return cell
    }

    func cell(_ point: NumbersAddress, in table: AEObject) throws -> NumbersCell {
        let object = try object(point, in: table)
        let formula = try ae.get(.formula, of: object)
        let value = try NumbersValue(ae.get(.value, of: object))
        let display = try ae.get(.formattedValue, of: object)
        let result = try NumbersCell(address: point, value: value, formula: formula.isMissing ? "" : formula.text(),
                                     display: display.isMissing ? "" : display.text())
        guard result.value.raw.utf8.count + result.formula.utf8.count + result.display.utf8.count <= 32768 else {
            throw AppleFailure.tooLarge
        }
        return result
    }

    func read(_ selection: NumbersSelection) throws -> [NumbersCell] {
        let table = try table(selection)
        var budget = 880_000
        return try selection.range.addresses.map {
            let result = try cell($0, in: table)
            budget -= try JSONEncoder().encode(result.json).count
            guard budget >= 0 else { throw AppleFailure.tooLarge }
            return result
        }
    }

    func verifyFormat(_ format: AEFormat, on cell: AEObject) throws {
        let actual = try ae.get(.format, of: cell).descriptor
        guard actual.descriptorType == typeEnumerated, actual.enumCodeValue == automationCode(format.rawValue)
        else { throw AppleFailure.conflict }
    }
}
