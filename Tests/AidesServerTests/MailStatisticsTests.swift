import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct MailStatisticsTests {
    @Test func scopesAndRoutes() throws {
        let routes = MailStatisticsService.routes
        #expect(routes.count == 12)
        #expect(Set(routes.map(\.profile)) == ["fastmail","outlook","imap","icloud"])
        for route in routes {
            let metric = try #require(MailStatistics.Metric(rawValue:route.operation))
            #expect(route.action == "read" && route.callers == ["widget"] && route.inputs.isEmpty)
            #expect(route.scopes == ["mail.list","mail.sync",metric.scope])
            let operations: Set<String> = ["refresh",route.operation]
            #expect(MailStatistics.selected(scopes:route.scopes,operations:operations) == [metric])
            for missing in route.scopes {
                #expect(MailStatistics.selected(scopes:route.scopes.subtracting([missing]),operations:operations).isEmpty)
            }
            for missing in operations {
                #expect(MailStatistics.selected(scopes:route.scopes,operations:operations.subtracting([missing])).isEmpty)
            }
        }
    }

    @Test func calendarAndProjection() throws {
        let zone = try #require(TimeZone(identifier:"America/New_York"))
        let plan = MailStatistics(metrics:Set(MailStatistics.Metric.allCases),zone:zone)
        // 23-hour day. The right endpoint belongs to the following date.
        let start = try MailStatistics.Item.timestamp("2026-03-08T05:00:00Z")
        let end = try MailStatistics.Item.timestamp("2026-03-09T04:00:00.000Z")
        let items: [MailStatistics.Item] = [
            .init(starred:true,unread:true,received:start),
            .init(starred:true,unread:false,received:end),
            .init(starred:false,unread:true,received:start.addingTimeInterval(-1))
        ]
        let changes = try plan.changes(items,partial:true,at:start)
        #expect(changes.count == 3)
        for change in changes {
            guard case .upsert(let key,let value) = change else { Issue.record("Unexpected deletion"); continue }
            let metric = try #require(MailStatistics.Metric(rawValue:String(key.dropFirst(5))))
            let cache = SyncSnapshot(result:.object(["value":value,"updated":.string("time")]),lastRefresh:0,stale:false)
            let result = MailStatisticsService.projection(cache,metric:metric,now:start)
            #expect(result == .object(["status":.string("partial"),"count":.int(metric == .important ? 2:1),
                                       "updated":.string("time"),"stale":.bool(false)]))
            #expect(MailStatisticsService.projection(cache,metric:metric,now:end)["stale"] == .bool(metric == .today))
        }
        #expect(MailStatisticsService.projection(nil,metric:.pending) == .object(["status":.string("empty")]))
        #expect(throws:ComponentAdapterError.invalid) {
            try plan.changes(Array(repeating:items[0],count:51),partial:false)
        }
    }
}
