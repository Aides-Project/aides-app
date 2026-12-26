import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct XeroTileWeekTests {
    typealias J = ComponentJSON
    static let zero = J.object([
        "source":.string("xero"),"status":.string("ok"),"fetched":.string("2026-01-04T23:59:59Z"),
        "from":.string("2025-12-29"),"to":.string("2026-01-04"),
        "count":.number(0),"items":.array([.object(["count":.number(0)])])
    ])

    @Test func originalUTCDatesAndMissingCount() throws {
        let zero = try #require(XeroTileWeek(Self.zero))
        #expect(zero.count == 0)
        #expect(zero.from == "2025-12-29" && zero.to == "2026-01-04")
        let partial = Self.zero.updating("status",.string("partial")).updating("count",nil).updating("items",.array([]))
        let unknown = try #require(XeroTileWeek(partial))
        #expect(unknown.count == nil)
        #expect(unknown.fetched == zero.fetched)
        #expect(XeroTileWeek(partial.updating("count",.number(0))) == nil)
        #expect(XeroTileWeek(partial.updating("status",.string("ok"))) == nil)
        #expect(XeroTileWeek(Self.zero.updating("fetched",.string("2026-01-05T00:00:00Z"))) == nil)
    }

    @Test func rejectOtherSourcesBillingDetailsAndMalformedWindows() {
        for invalid in [
            Self.zero.updating("source",.string("stripe")),
            Self.zero.updating("tenant",.string("unexpected")),
            Self.zero.updating("from",.string("2025-12-28")),
            Self.zero.updating("to",.string("2026-01-05")),
            Self.zero.updating("status",.string("offline")),
            Self.zero.updating("count",.number(1)),
            Self.zero.updating("items",.array([.object(["count":.number(0),"id":.string("invoice")])]))
        ] { #expect(XeroTileWeek(invalid) == nil) }
        for value in [-1.0,0.5,1001.0] {
            let row = J.object(["count":.number(value)])
            #expect(XeroTileWeek(Self.zero.updating("count",.number(value)).updating("items",.array([row]))) == nil)
        }
    }
    @Test func acceptOnlyManualWeekBySelectedResource() throws {
        let week = J.object(["id":.string("week"),"operation":.string("week"),
                             "input":.object(["resource":.string("$state.resource")])])
        let content = J.object(["presentationVersion":.number(4),"title":.string("Xero"),"target":.string("xero"),
                               "layout":.array([.object(["type":.string("text"),"text":.string("Week")])]),
                               "dataSources":.array([week])])
        try XeroTileWeek.validate(ComponentPage(content,tables:["en":.object([:])]))
        for invalid in [
            content.updating("target",.string("other")),
            content.updating("state",.object(["resource":.string("other")])),
            content.updating("refresh",.number(3600)),
            content.updating("dataSources",.array([week.updating("operation",.string("invoice"))])),
            content.updating("dataSources",.array([week.updating("input",.object(["resource":.string("other")]))]))
        ] {
            #expect(throws: (any Error).self) { try XeroTileWeek.validate(ComponentPage(invalid,tables:["en":.object([:])])) }
        }
    }
}
