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
        func details(_ item: ComponentJSON) -> [String] { PresentationRows.compactDetails(item,columns:fields) }
        #expect(details(base) == ["State Off"])
        #expect(details(base.updating("state",.string("unavailable"))) == ["State Unavailable"])
        #expect(details(base.updating("level",.number(0))) == ["State Off", "Level (%) 0"])
        let sensor = base.updating("unit",.string("lx")).updating("state",.string("134.5"))
        #expect(details(sensor) == ["State 134.5", "Unit lx"])
        #expect(details(sensor.updating("level",.string("39"))) == ["State 134.5", "Unit lx"])
        #expect(details(base.updating("state",.string(" \t\n"))) == [])
        #expect(details(base.updating("state",.string(""))) == [])
        #expect(fields[3].display(base["unit"]) == "")
        #expect(base.text("state") == "off" && base.text("id") == "light.desk")
    }

    @Test func missingAndNullPlaceholdersAndFalseStayDistinctFromBlank() throws {
        var fields = try columns()
        let item = ComponentJSON.object(["title":.string("Sensor"),"state":.bool(false),"unit":.null])
        let expected = ["State " + fields[2].display(.bool(false)), "Unit —"]
        #expect(PresentationRows.compactDetails(item,columns:fields) == expected)
        fields[3].emptyText = "Not measured"
        #expect(PresentationRows.compactDetails(item.updating("unit",.string("")),columns:fields)
            == [expected[0], "Unit Not measured"])
        #expect(PresentationRows.compactDetails(item,columns:[]) == [])
        #expect(PresentationRows.compactDetails(item,columns:[fields[1]]) == [])
    }
    @Test func collectionNeedsCompletedRowsEvenWhenOptionsArriveFirst() throws {
        let page = try ComponentPage(.object([
            "title":.string("Records"), "layout":.array([
                .object(["type":.string("list"),"source":.string("main"),"fields":.array([.string("title")])])]),
            "dataSources":.array([.object(["id":.string("main"), "operation":.string("read")])])
        ]))
        func empty(_ list: ComponentJSON?) -> Bool {
            var data = ["choices": ComponentJSON.object(["title":.string("Options")])]
            data["main"] = list
            return page.primaryListEmpty(data:data, fields:.object([:]))
        }
        let response = ComponentJSON.object(["items":.array([])])
        #expect(empty(response))
        #expect(!empty(nil))
        #expect(!empty(.null))
        #expect(!empty(response.updating("partial",.bool(true))))
        #expect(!empty(response.updating("status",.string("timeout"))))
        #expect(!empty(.array([.object(["title":.string("Row")])])))
        #expect(PresentationResult.notice(result:response, itemsKey:"items") == nil)
        #expect(PresentationResult.notice(result:response.updating("status",.string("denied")), itemsKey:"items") == .insufficientPermissions)
        #expect(PresentationResult.notice(result:response.updating("status",.string("timeout")), itemsKey:"items") == .timedOut)
        #expect(ExternalServiceState.classify(URLError(.timedOut)) == .timedOut)
        #expect(ExternalServiceState.classify(URLError(.notConnectedToInternet)) == .offline)
        #expect(PresentationResult.notice(result:response.updating("status",.string("timedOut")), itemsKey:nil) == .timedOut)
        #expect(PresentationResult.notice(result:.object([:]), itemsKey:"items") == .unavailable)
    }
}
