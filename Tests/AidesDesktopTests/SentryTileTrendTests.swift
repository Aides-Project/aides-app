import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct SentryTileTrendTests {
    typealias J = ComponentJSON
    static let resource = "12/34/demo/team/web"
    static func data(_ status: String = "ok", current: Int = 3, previous: Int = 5) -> J {
        let row = J.object(["current":.number(Double(current)), "previous":.number(Double(previous)),
                            "delta":.number(Double(current - previous))])
        return .object(["source":.string("sentry"),"organization":.string("12"),"project":.string("34"),
                        "environment":.string("demo"),"resource":.string(resource),"days":.number(7),
                        "start":.string("2026-03-04T08:01:02Z"),"end":.string("2026-03-11T08:01:02Z"),
                        "fetched":.string("2026-03-11T08:01:07Z"),"status":.string(status),
                        "items":.array(status == "ok" ? [row] : [])])
    }

    @Test func comparesOnlyMeasuredDistinctCounts() {
        for (current,previous) in [(0,0),(200,0),(0,200),(3,5)] {
            let data = Self.data(current:current,previous:previous)
            #expect(SentryTileTrend(data,resource:Self.resource)?.outcome ==
                        .counts(current:current,previous:previous,delta:current-previous))
        }
        for (current,previous) in [(201,0),(0,-1),(-1,2),(3,201)] {
            #expect(SentryTileTrend(Self.data(current:current,previous:previous),resource:Self.resource) == nil)
        }
    }

    @Test func incompleteIsNeverZero() {
        let outcomes: [String:SentryTileTrend.Outcome] = [
            "partial":.partial,"empty":.empty,"offline":.offline,"forbidden":.forbidden,"unavailable":.unavailable,
            "rateLimited":.rateLimited(seconds:30)
        ]
        for (status,outcome) in outcomes {
            let data = Self.data(status).updating("retryAfter",status == "rateLimited" ? .number(30) : nil)
            #expect(SentryTileTrend(data,resource:Self.resource)?.outcome == outcome)
            #expect(SentryTileTrend(data.updating("items",Self.data()["items"]),resource:Self.resource) == nil)
        }
        for value in [0,1.5,86401] {
            let data = Self.data("rateLimited").updating("retryAfter",.number(value))
            #expect(SentryTileTrend(data,resource:Self.resource) == nil)
        }
    }

    @Test func rejectsCrossScopeWindowAndUntrustedFields() throws {
        let data = Self.data(), row = try #require(data.items("items").first)
        let changes: [String:J] = [
            "source":.string("other"),"resource":.string("12/34/demo"),"organization":.number(12),
            "project":.string("35"),"environment":.string("Demo"),"days":.string("7"),
            "start":.string("2026-03-04T09:01:02Z"),"end":.string("2026-03-11T08:01:02+00:00"),
            "fetched":.string("2026-03-11T08:01:01Z"),"status":.string("unknown"),"event":.string("untrusted")
        ]
        for (key,value) in changes {
            #expect(SentryTileTrend(data.updating(key,value),resource:Self.resource) == nil)
        }
        for rows: [J] in [[],[row,row],[row.updating("current",.number(3.5))],[row.updating("link",.string("bad"))],
                           [row.updating("previous",nil)],[row.updating("delta",.number(2))]] {
            #expect(SentryTileTrend(data.updating("items",.array(rows)),resource:Self.resource) == nil)
        }
        #expect(SentryTileTrend(data,resource:"12/34/demo/team/app") == nil)
    }
}
