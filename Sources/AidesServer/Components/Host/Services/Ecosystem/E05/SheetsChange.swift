import AidesCore
import Foundation

struct SheetsChange {
    let body: CJ
    let proposal: [Int:String]
    let version: String
    private let expected: [Int:CJ]
    private let style: Bool

    init(_ grid: SheetsGrid, mode: String, draft: String, authority: CJ) throws {
        guard !grid.blocked else { throw ComponentAdapterError.denied }
        let range = grid.range, count = grid.cells.count
        var proposed = [Int:String](), expected = [Int:CJ]()
        let request: CJ
        style = mode == "format"
        if style {
            let field: String, format: CJ
            switch draft {
            case "bold","regular":
                field = "userEnteredFormat.textFormat.bold"
                format = .object(["textFormat":.object(["bold":.bool(draft == "bold")])])
            case "decimal","percent","date":
                field = "userEnteredFormat.numberFormat"
                let type = draft == "date" ? "DATE" : (draft == "percent" ? "PERCENT" : "NUMBER")
                let pattern = draft == "date" ? "yyyy-mm-dd" : (draft == "percent" ? "0.00%" : "0.00")
                format = .object(["numberFormat":.object(["type":.string(type),"pattern":.string(pattern)])])
            default: throw ComponentAdapterError.invalid
            }
            request = .object(["repeatCell":.object(["range":range.grid(grid.id),"fields":.string(field),
                                                     "cell":.object(["userEnteredFormat":format])])])
            for i in 0..<count { proposed[i] = draft; expected[i] = format }
        } else {
            let lastRow = mode == "append" || mode == "formula"
            let start = lastRow ? count - range.width : 0
            if mode == "append" {
                // Append to the explicitly selected table only, without the
                // API's implicit table detection or any shift of other cells.
                guard range.height >= 2, grid.cells.suffix(range.width).allSatisfy({
                    $0["userEnteredValue"] == nil && $0["effectiveValue"] == nil && $0["formattedValue"] == nil
                }), grid.cells[(start - range.width)..<start].contains(where:{ $0["userEnteredValue"] != nil })
                else { throw ComponentAdapterError.conflict }
            }
            let lines = draft.components(separatedBy:"\n")
            guard draft.utf8.count <= 4096, lines.count == count - start else { throw ComponentAdapterError.invalid }
            var rows = [CJ](), values = [CJ]()
            for (offset,line) in lines.enumerated() {
                let index = start + offset
                let entered: CJ
                guard !line.isEmpty, line.rangeOfCharacter(from:.controlCharacters) == nil else {
                    throw ComponentAdapterError.invalid
                }
                switch mode {
                case "text","append":
                    entered = .object(["stringValue":.string(line)])
                case "number":
                    guard line.wholeMatch(of:/-?(0|[1-9][0-9]*)(\.[0-9]+)?/) != nil,
                          line.filter(\.isNumber).count <= 15, let value = Double(line), value.isFinite else {
                        throw ComponentAdapterError.invalid
                    }
                    entered = .object(["numberValue":.number(value)])
                case "formula":
                    guard range.width == 1, count > 1, grid.cells.dropLast().allSatisfy({
                        if case .number = $0["userEnteredValue"]?["numberValue"] { return true }
                        return false
                    }), ["SUM","AVERAGE","MIN","MAX","COUNT"].contains(where:{
                        line == "=\($0)(\(range.address(0)):\(range.address(count-2)))"
                    }) else { throw ComponentAdapterError.invalid }
                    entered = .object(["formulaValue":.string(line)])
                default: throw ComponentAdapterError.invalid
                }
                proposed[index] = line
                expected[index] = entered
                values.append(.object(["userEnteredValue":entered]))
                if values.count == range.width {
                    rows.append(.object(["values":.array(values)]))
                    values.removeAll()
                }
            }
            request = .object(["updateCells":.object(["range":range.grid(grid.id,lastRow:lastRow),
                                                      "fields":.string("userEnteredValue"),"rows":.array(rows)])])
        }
        self.expected = expected
        proposal = proposed
        body = .object(["requests":.array([request])])
        let basis = CJ.array([authority,grid.source,.string(range.a1),.string(mode),.string(draft),body])
        version = ComponentAdapterHost.digest(try JSONEncoder.sortedComponent(basis))
    }

    func verify(_ readback: SheetsGrid) throws {
        for (index,wanted) in expected {
            guard readback.cells.indices.contains(index) else { throw ComponentAdapterError.unknown }
            let cell = readback.cells[index]
            if style {
                let format = cell["userEnteredFormat"]
                if let number = wanted["numberFormat"] {
                    guard format?["numberFormat"] == number else { throw ComponentAdapterError.unknown }
                } else if (format?["textFormat"]?["bold"] ?? .bool(false)) != wanted["textFormat"]?["bold"] {
                    throw ComponentAdapterError.unknown
                }
            } else {
                guard let actual = cell["userEnteredValue"],
                      try JSONEncoder.sortedComponent(actual) == JSONEncoder.sortedComponent(wanted) else {
                    throw ComponentAdapterError.unknown
                }
            }
        }
    }
}
