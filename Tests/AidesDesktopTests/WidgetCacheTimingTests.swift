import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct WidgetCacheTimingTests {
    @Test func ageUsesTheResponseAndNeverExtendsStaleValues() throws {
        typealias J = ComponentJSON
        let raw = J.object(["widgetTiming": .object(["staleAt": .number(3800.25),
                                                     "unavailableAt": .number(86600.25)])])
        let rss = try #require(WidgetCacheTiming(raw))
        #expect(rss.boundaries.count == 2)
        #expect(rss.age(at: Date(timeIntervalSince1970: 3800)) == .current)
        #expect(rss.age(at: Date(timeIntervalSince1970: 3801)) == .stale)
        #expect(rss.age(at: Date(timeIntervalSince1970: 86600)) == .stale)
        #expect(rss.age(at: Date(timeIntervalSince1970: 86600.25)) == .unavailable)
        #expect(WidgetCacheTiming(.object(["data": raw])) == nil)
        let mail = try #require(WidgetCacheTiming(.object(["widgetTiming": .object(["staleAt": .number(500)])])))
        let fresh = J.object(["count": .number(2), "stale": .bool(false)])
        let stale = fresh.updating("stale", .bool(true))
        #expect(mail.boundaries.count == 1)
        #expect(mail.mail(fresh, at: Date(timeIntervalSince1970: 499)) == fresh)
        #expect(mail.mail(stale, at: Date(timeIntervalSince1970: 499)) == stale)
        #expect(mail.mail(fresh, at: Date(timeIntervalSince1970: 500)) == stale)
    }
}
