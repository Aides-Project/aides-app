import AidesCore
import Testing
@testable import AidesDesktop

@MainActor
struct NoticeSelectionTests {
    @Test func selectsBeyondFiveHundredWithoutBroadeningFilters() throws {
        let notice = try #require(NoticeSelection(.object(["view":.string("page"),"operation":.string("list"),
            "record":.string("$state.other"),"recordVersion":.number(2)])))
        let source = ComponentJSON.object(["operation":.string("list"),"input":.object([
            "offset":.number(100),"sort":.string("date"),"filter":.object(["tag":.string("$state.tag")])])])
        let rows = (1...500).map { ComponentJSON.object(["id":.string(String($0)),"version":.number(1)]) }
        let page = ComponentJSON.object(["revision":.number(17),"partial":.bool(true),"items":.array(rows)])
        let fields = ComponentJSON.object(["tag":.string("study"),"other":.string("wrong")])
        let input = try #require(try notice.lookup(source,fields:fields,result:page))
        #expect(input["ids"] == .array([.string("$state.other")]))
        #expect(input["revision"] == .number(17) && input["offset"] == nil)
        #expect(input["filter"]?["tag"] == .string("study") && input["sort"] == .string("date"))
        #expect(try notice.lookup(source.updating("operation",.string("other")),fields:fields,result:page) == nil)
        let restricted = source.updating("input",.object(["ids":.array([.string("1")])]))
        #expect(try notice.lookup(restricted,fields:fields,result:page) == nil)
        let row = ComponentJSON.object(["id":.string("$state.other"),"version":.number(2)])
        let current = page.updating("items",.array([row]))
        #expect(try notice.lookup(source,fields:fields,result:current) == nil)
        #expect(notice.matches(current))
        #expect(!notice.matches(page.updating("items",.array([row.updating("version",.number(3))]))))
    }
}
