import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ChatSourceEvidenceTests {
    private let address = "https://journal.test/feed"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let execution = CJ.object([
        "adapter": .string("host"), "capability": .string("service"), "action": .string("read"),
        "profile": .object(["id": .string("rss")])
    ])

    private func card(lifetime: TimeInterval? = 30) -> ComponentChatCard {
        let rows: [[String:CJ]] = [
            ["source": .string(address), "text": .string("BODY_NOT_FOR_PANEL")],
            ["items.title": .string("本地测试"), "items.link": .string("https://article.test/news?private=PRIVATE"),
             "items.date": .string("2026-01-01T00:00:00Z")],
            ["items.title": .string("Feed only"), "items.link": .string("https://attacker.test@journal.test/"),
             "items.date": .string("today")],
            ["items.title": .string("Bad\u{202E}title")]
        ]
        return ComponentChatCard(id: UUID(), task: UUID(), installation: UUID(), binding: UUID(), page: nil,
                                 component: "RSS", operation: "find", source: "Find", layout: "list",
                                 fields: rows.flatMap { $0.keys }, rows: rows, partial: false, createdAt: now,
                                 expires: lifetime.map { now.addingTimeInterval($0) }, action: nil)
    }

    @Test func webSourcesProjectOnlyArticleTitlesDomainsAndRealDates() throws {
        let feed = try #require(ChatSourceEvidence.Feed.rss(card(), execution: execution, resources: [address], now: now))
        #expect(feed.domain == "journal.test")
        #expect(feed.articles.map(\.domain) == ["article.test", "journal.test"])
        #expect(feed.articles.map(\.title) == ["本地测试", "Feed only"])
        #expect(feed.articles.first?.published?.ISO8601Format() == "2026-01-01T00:00:00Z")
        #expect(feed.articles.last?.published == nil)
        let wire = String(decoding: try JSONEncoder().encode(feed), as: UTF8.self)
        #expect(!wire.contains("PRIVATE"))
        #expect(!wire.contains("BODY_NOT_FOR_PANEL"))
        #expect(!wire.contains("https"))
    }

    @Test func webSourcesRequireTheSpecificHostRouteGrantAndLease() {
        typealias Feed = ChatSourceEvidence.Feed
        #expect(Feed.rss(card(), execution: .object([:]), resources: [address], now: now) == nil)
        #expect(Feed.rss(card(), execution: execution, resources: [], now: now) == nil)
        #expect(Feed.rss(card(lifetime: nil), execution: execution, resources: [address], now: now) == nil)
        #expect(Feed.rss(card(lifetime: 0), execution: execution, resources: [address], now: now) == nil)
    }

    @Test func oldHostEvidenceRemainsReadable() throws {
        let legacy = try JSONEncoder().encode(ContextEvidence("Excerpt"))
        let evidence = try JSONDecoder().decode(ChatSourceEvidence.self, from: legacy)
        #expect(evidence.text == "Excerpt")
        #expect(evidence.feed == nil)
    }
}
