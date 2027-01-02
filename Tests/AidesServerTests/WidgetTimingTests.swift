import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WidgetTimingTests {
    @Test func ruleDayNotReaderMidnight() async {
        let cache = SyncSnapshot(result: .object(["updated": .string("test"), "value": .object([
            "count": .int(2), "partial": .bool(false), "start": .int(200), "end": .int(500)])]),
            lastRefresh: 220, stale: false)
        for time in [199, 200, 499, 500] {
            let result = await WidgetReadTiming.project {
                let value = MailStatisticsService.projection(cache, metric: .today, now: Date(timeIntervalSince1970: Double(time)))
                return .object(["status": .string("ok"), "data": value])
            }
            let fresh = (200..<500).contains(time)
            #expect(result["data"]?["stale"] == .bool(!fresh))
            #expect(result["widgetTiming"]?["staleAt"] == (fresh ? CJ.int(500) : nil))
            #expect(result["data"]?["widgetTiming"] == nil)
        }
        let unrelated = await WidgetReadTiming.project {
            let value = MailStatisticsService.projection(cache, metric: .important)
            return .object(["status": .string("ok"), "data": value])
        }
        #expect(unrelated["widgetTiming"] == nil)
    }

    @Test func onlyWinningForegroundCacheHasLifetime() async {
        let response = CJ.object(["status": .string("ok"), "data": .object([:])])
        let timed = await WidgetReadTiming.project {
            WidgetReadTiming.rss(stored: Date(timeIntervalSince1970: 200.25))
            return response
        }
        #expect(timed["widgetTiming"]?["staleAt"] == .number(3800.25))
        #expect(timed["widgetTiming"]?["unavailableAt"] == .number(86600.25))
        let sync = await WidgetReadTiming.project { response }
        #expect(sync == response)
    }
}
