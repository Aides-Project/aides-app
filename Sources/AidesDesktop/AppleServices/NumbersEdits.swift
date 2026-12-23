import AidesCore
import Foundation

extension NumbersBook {
    typealias ReadBack = (NumbersBook) throws -> [String: ComponentJSON]

    /// Each branch edits only the controlled copy. Its return value must be
    /// invoked on the freshly reopened output before publication.
    func edit(_ action: NumbersPlan.Action) throws -> ReadBack {
        switch action {
        case .savecopy, .create:
            let expected = try inventory()
            let sample = try NumbersExport.capture(self)
            return { saved in
                guard try saved.inventory() == expected, try NumbersExport.capture(saved).samples == sample.samples else {
                    throw AppleFailure.conflict
                }
                return [:]
            }
        case let .addSheet(name):
            try ensureNew(name, kind: .sheet, parent: document)
            _ = try ae.make(.sheet, in: document, properties: [.name: .text(name)])
            return { saved in _ = try saved.sheet(name); return [:] }
        case let .renameSheet(sheetName, title):
            try ensureNew(title, kind: .sheet, parent: document)
            try ae.set(.name, of: sheet(sheetName), to: .text(title))
            return { saved in _ = try saved.sheet(title); return [:] }
        case let .selectSheet(name):
            try ae.set(.activeSheet, of: document, to: .reference(sheet(name)))
            return { saved in
                let active = saved.document.property(.activeSheet)
                guard try saved.ae.get(.name, of: active).text() == name else { throw AppleFailure.conflict }
                return [:]
            }
        case let .addTable(sheetName, name, rows, columns):
            let parent = try sheet(sheetName)
            try ensureNew(name, kind: .table, parent: parent)
            _ = try ae.make(.table, in: parent, properties: [
                .name: .text(name), .rowCount: .integer(rows), .columnCount: .integer(columns)
            ])
            return { saved in
                let actual = try saved.dimensions(saved.table(sheetName, name))
                guard actual.rows == rows, actual.columns == columns else { throw AppleFailure.conflict }
                return [:]
            }
        case let .renameTable(sheetName, tableName, title):
            try ensureNew(title, kind: .table, parent: sheet(sheetName))
            try ae.set(.name, of: table(sheetName, tableName), to: .text(title))
            return { saved in _ = try saved.table(sheetName, title); return [:] }
        case let .edit(sheetName, tableName, kind, index, edit):
            let target = try table(sheetName, tableName)
            let expected = try dimensions(target).changing(kind, index: index, edit: edit)
            let line = target.child(kind, .index(index))
            guard try ae.get(.address, of: line).int() == index else { throw AppleFailure.conflict }
            try ae.edit(edit, line)
            return { saved in
                guard try saved.dimensions(saved.table(sheetName, tableName)) == expected else { throw AppleFailure.conflict }
                return [:]
            }
        case let .cells(selection, values):
            let target = try table(selection)
            for (address, value) in zip(selection.range.addresses, values) {
                let cell = try object(address, in: target)
                if case .text = value {
                    try ae.set(.format, of: cell, to: .format(.text))
                    try verifyFormat(.text, on: cell)
                }
                try ae.set(.value, of: cell, to: value.literal())
            }
            return { saved in
                let cells = try saved.read(selection)
                guard cells.map(\.value) == values, cells.allSatisfy({ $0.formula.isEmpty }) else {
                    throw AppleFailure.conflict
                }
                return selection.result(cells)
            }
        case let .formula(selection, formula):
            return try apply(formula, to: selection)
        case let .sort(selection, column, ascending):
            let target = try table(selection)
            try dimensions(target).requireSort(selection.range, column: column)
            let before = try read(selection)
            try ae.sort(target, column: column, ascending: ascending)
            return { saved in
                try saved.dimensions(saved.table(selection)).requireSort(selection.range, column: column)
                let sorted = try saved.read(selection)
                try NumbersSort.verify(before, sorted, selection: selection, column: column, ascending: ascending)
                return selection.result(sorted)
            }
        case let .format(selection, format):
            let target = try table(selection)
            let before = try read(selection)
            for cell in before where format != .text {
                if case let .text(raw) = cell.value, NumbersValue.risky(raw) { throw AppleFailure.invalid }
            }
            for point in selection.range.addresses {
                try ae.set(.format, of: object(point, in: target), to: .format(format))
            }
            return { saved in
                let table = try saved.table(selection)
                for point in selection.range.addresses {
                    try saved.verifyFormat(format, on: saved.object(point, in: table))
                }
                let cells = try saved.read(selection)
                guard before.map(\.formula) == cells.map(\.formula) else { throw AppleFailure.conflict }
                return selection.result(cells)
            }
        case .open, .templates, .inspect, .export, .csv: throw AppleFailure.unauthorized
        }
    }

    private func ensureNew(_ title: String, kind: AEKind, parent: AEObject) throws {
        guard try !Self.named(kind, in: parent, ae: ae).contains(where: {
            $0.0.caseInsensitiveCompare(title) == .orderedSame
        }) else { throw AppleFailure.conflict }
    }

    private func apply(_ formula: NumbersFormula, to selection: NumbersSelection) throws -> ReadBack {
        let target = try table(selection)
        // A formula in an input cell could indirectly read a different
        // range, a second sheet or an external data source.
        for address in formula.references {
            let field = try ae.get(.formula, of: object(address, in: target))
            guard field.isMissing else { throw AppleFailure.unauthorized }
        }
        try ae.set(.value, of: object(formula.address, in: target), to: .formula(formula.expression))
        let before = try cell(formula.address, in: target)
        guard formula.matches(before.formula), before.value != .empty, !before.display.isEmpty,
              before.value.kind != "text" else { throw AppleFailure.conflict }
        return { saved in
            let result = try saved.cell(formula.address, in: saved.table(selection))
            guard formula.matches(result.formula), result.value == before.value, result.display == before.display
            else { throw AppleFailure.conflict }
            return selection.result([result])
        }
    }
}
