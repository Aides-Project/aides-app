import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupH06CompactRowTests {
    private func columns() throws -> [PageColumn] {
        let page = try ComponentPage(.object(["title":.string("Room"),"layout":.array([
            .object(["type":.string("text"),"text":.string("Devices")])])]))
        let node = ComponentJSON.object(["columns":.object([
            "id":.object(["detail":.bool(true)]), "state":.object(["label":.string("State")]),
            "unit":.object(["label":.string("Unit")]), "level":.object(["label":.string("Level (%)")])
        ]),"children":.array([.object(["initialField":.string("state"),
            "options":.array([.string("off"),.string("unavailable")]),
            "optionLabels":.array([.string("Off"),.string("Unavailable")])])])])
        return ["id","title","state","unit","level"].map { PageColumn($0,in:node,page:page) }
    }

    @Test func compactRowsOmitBlankLabelPairsWithoutChangingOtherColumns() throws {
        let fields = try columns()
        let base = ComponentJSON.object(["title":.string("Desk"),"id":.string("light.desk"),
            "unit":.string(""),"level":.string(""),"state":.string("off")])
        func details(_ item: ComponentJSON) -> String { PresentationRows.compactDetails(item,columns:fields) }
        #expect(details(base) == "State Off")
        #expect(details(base.updating("state",.string("unavailable"))) == "State Unavailable")
        #expect(details(base.updating("level",.number(0))) == "State Off  ·  Level (%) 0")
        let sensor = base.updating("unit",.string("lx")).updating("state",.string("134.5"))
        #expect(details(sensor) == "State 134.5  ·  Unit lx")
        #expect(details(sensor.updating("level",.string("39"))) == "State 134.5  ·  Unit lx  ·  Level (%) 39")
        #expect(details(base.updating("state",.string(" \t\n"))) == "")
        #expect(details(base.updating("state",.string(""))) == "")
        #expect(fields[3].display(base["unit"]) == "")
        #expect(base.text("state") == "off" && base.text("id") == "light.desk")
    }

    @Test func missingAndNullPlaceholdersAndFalseStayDistinctFromBlank() throws {
        var fields = try columns()
        let item = ComponentJSON.object(["title":.string("Sensor"),"state":.bool(false),"unit":.null])
        let expected = "State " + fields[2].display(.bool(false)) + "  ·  Unit —  ·  Level (%) —"
        #expect(PresentationRows.compactDetails(item,columns:fields) == expected)
        fields[3].emptyText = "Not measured"
        #expect(PresentationRows.compactDetails(item.updating("unit",.string("")),columns:fields)
            == expected.replacingOccurrences(of:"Unit —",with:"Unit Not measured"))
        #expect(PresentationRows.compactDetails(item,columns:[]) == "")
        #expect(PresentationRows.compactDetails(item,columns:[fields[1]]) == "")
    }
}
