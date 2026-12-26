import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct StripeTileReportTests {
    typealias J = ComponentJSON
    static let first = J.object(["currency":.string("JPY"),"count":.number(2),"remaining":.number(3501),
                                 "partialCount":.number(1)])
    static let raw = J.object(["source":.string("stripe"),"environment":.string("sandbox"),"unit":.string("minor"),
        "fetched":.string("2024-03-01T00:02:00Z"),"from":.string("2024-02-01"),"to":.string("2024-03-01"),
        "status":.string("ok"),"items":.array([first,first.updating("currency",.string("USD"))
            .updating("remaining",.number(9007199254740991))])])

    @Test func minorUnitsAndPartialCoverageRemainDistinct() throws {
        let report = try #require(StripeTileReport(Self.raw))
        #expect(report.balances == [.init(id:"JPY",count:2,remaining:3501),
                                    .init(id:"USD",count:2,remaining:9007199254740991)])
        let empty = Self.raw.updating("items",.array([]))
        #expect(StripeTileReport(empty) == nil)
        #expect(StripeTileReport(empty.updating("status",.string("empty")))?.partial == false)
        #expect(StripeTileReport(empty.updating("status",.string("partial")))?.partial == true)
        #expect(StripeTileReport(Self.raw.updating("status",.string("partial")))?.balances == report.balances)
    }

    @Test func rejectsUntrustedContextsAndDetails() {
        for key in ["from","to","fetched","source","status","unit","environment"] {
            #expect(StripeTileReport(Self.raw.updating(key,.string("other"))) == nil)
        }
        #expect(StripeTileReport(Self.raw.updating("url",.string("private"))) == nil)
        #expect(StripeTileReport(Self.raw.updating("from",.string("2024-02-02"))) == nil)
        let row = Self.first
        for candidate in [row.updating("id",.string("in_Test")),row.updating("currency",.string("usd")),
            row.updating("count",.number(0)),row.updating("count",.number(401)),
            row.updating("partialCount",.number(3)),row.updating("remaining",.number(-1)),
            row.updating("remaining",.number(9007199254740992)),row.updating("remaining",.number(1.5))] {
            #expect(StripeTileReport(Self.raw.updating("items",.array([candidate]))) == nil)
        }
        #expect(StripeTileReport(Self.raw.updating("items",.array([row,row]))) == nil)
    }
}
