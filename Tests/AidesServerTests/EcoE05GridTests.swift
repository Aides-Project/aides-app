import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoE05GridTests {
    static func root(title: String = "2026", id: Int = 7, height: Int = 20, locked: Bool = false,
                     last: CJ? = nil) -> CJ {
        let first = CJ.object(["userEnteredValue":.object(["numberValue":.number(1.25)]),
                               "effectiveValue":.object(["numberValue":.number(1.25)]),
                               "formattedValue":.string("1,25")])
        let date = CJ.object(["userEnteredValue":.object(["numberValue":.int(46023)]),
                              "effectiveValue":.object(["numberValue":.int(46023)]),
                              "formattedValue":.string("01.01.2026")])
        let rows = ([first,date] + (last.map { [$0] } ?? [])).map { CJ.object(["values":.array([$0])]) }
        let size = CJ.object(["rowCount":.int(height),"columnCount":.int(4)])
        let props = CJ.object(["title":.string(title),"sheetId":.int(id),"gridProperties":size])
        let data = CJ.object(["startColumn":.int(1),"startRow":.int(2),"rowData":.array(rows)])
        let protection = CJ.object(["range":.object(["sheetId":.int(id),"startRowIndex":.int(4)])])
        let sheet = CJ.object(["properties":props,"data":.array([data]),
                               "protectedRanges":.array(locked ? [protection] : [])])
        return .object(["spreadsheetId":.string("F"),"sheets":.array([sheet]),
                        "properties":.object(["title":.string("Ledger"),"locale":.string("de_DE"),
                                              "timeZone":.string("Europe/Berlin")])])
    }

    func grid(_ root: CJ = Self.root()) throws -> SheetsGrid {
        try SheetsGrid(root,file:"F",range:SheetsRange("B3:B5"),sheet:"2026",sheetID:"7")
    }

    @Test func identityAndLocale() throws {
        for root in [Self.root(title:"Renamed"),Self.root(id:9),Self.root(height:4)] {
            #expect(throws: ComponentAdapterError.conflict) { try grid(root) }
        }
        let cells = try grid().result()["cells"]?.list ?? []
        #expect(cells.first?["raw"] == .string("1.25"))
        #expect(cells.first?["display"] == .string("1,25"))
        #expect(cells[1]["raw"] == .string("46023"))
        #expect(cells[1]["display"] == .string("01.01.2026"))
        #expect(cells.last?["kind"] == .string("blank"))
        #expect(throws: ComponentAdapterError.denied) {
            try SheetsChange(grid(Self.root(locked:true)),mode:"format",draft:"bold",authority:.null)
        }
    }

    @Test func rawAppendAndProof() throws {
        let input = "=IMPORTDATA(\"https://example.invalid\")"
        let plan = try SheetsChange(grid(),mode:"append",draft:input,authority:.string("a"))
        let edit = plan.body["requests"]?.list.first?["updateCells"]
        #expect(edit?["range"]?["sheetId"] == .int(7))
        #expect(edit?["range"]?["startRowIndex"] == .int(4))
        #expect(edit?["fields"] == .string("userEnteredValue"))
        let cell = edit?["rows"]?.list.first?["values"]?.list.first
        #expect(cell?["userEnteredValue"] == .object(["stringValue":.string(input)]))
        let after = try grid(Self.root(last:cell))
        try plan.verify(after)
        #expect(throws: ComponentAdapterError.conflict) {
            try SheetsChange(after,mode:"append",draft:input,authority:.string("a"))
        }
        #expect(throws: ComponentAdapterError.unknown) { try plan.verify(grid()) }
        for (source,draft,key) in [(Self.root(height:21),input,"a"),(Self.root(),"X","a"),(Self.root(),input,"b")] {
            let changed = try SheetsChange(grid(source),mode:"append",draft:draft,authority:.string(key))
            #expect(changed.version != plan.version)
        }
    }

    @Test func formulaAndNarrowFormat() throws {
        let change = try SheetsChange(grid(),mode:"formula",draft:"=SUM(B3:B4)",authority:.null)
        #expect(change.proposal == [2:"=SUM(B3:B4)"])
        for value in ["=IMPORTRANGE(A1)","=SUM(B3:B5)","=SUM(C3:C4)","=SUM(B3:B4)+1"] {
            #expect(throws: ComponentAdapterError.invalid) {
                try SheetsChange(grid(),mode:"formula",draft:value,authority:.null)
            }
        }
        let format = try SheetsChange(grid(),mode:"format",draft:"percent",authority:.null)
        #expect(format.body["requests"]?.list.first?["repeatCell"]?["fields"] == .string("userEnteredFormat.numberFormat"))
        #expect(throws: ComponentAdapterError.invalid) {
            try SheetsChange(grid(),mode:"number",draft:"1,25\n5\n1",authority:.null)
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try SheetsChange(grid(),mode:"text",draft:"incomplete",authority:.null)
        }
    }
}
