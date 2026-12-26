import AidesCore
import Foundation

extension ServerState {
    /// The ordinary citation gateway has already validated the locator and
    /// returned its text. Only a live card for this exact read can enrich it.
    func sourcePanel(task: UUID, key: String, device: UUID, text: String) throws -> ChatSourceEvidence {
        let matches = context.traces[task]?.sources.filter { $0.id == key } ?? []
        guard matches.count == 1, let source = matches.first else {
            throw StorageError("This source is no longer available.")
        }
        guard source.kind == .reference, source.location.position.hasPrefix("operation/") else {
            return ChatSourceEvidence(text: text)
        }
        // Operation evidence includes an internal digest for audit clients.
        // It isn't display text. Do not turn it into an export or a lookup.
        let fallback = ChatSourceEvidence(text: "")
        guard let request = context.requests[task], request.deviceID == device,
              let cards = context.chatCards[task]?.filter({ $0.source == source.location }), cards.count == 1,
              let id = cards.first?.card.id,
              let record = try? checkedChatCard(task: task, id: id, device: device),
              record.source == source.location, record.receipt == nil,
              let grant = try? ChatCardRecord.Authority(state: self, request: request, source: source.location,
                                                       operation: record.card.operation),
              let feed = ChatSourceEvidence.Feed.rss(record.card, execution: grant.execution,
                                                     resources: grant.settings["resources"]?.strings ?? [])
        else { return fallback }
        return ChatSourceEvidence(text: "", feed: feed)
    }
}

extension ChatSourceEvidence.Feed {
    /// RSSService supplies these fields from a user-bound feed. Never parse
    /// an article URL out of the reply or an arbitrary connector's payload.
    static func rss(_ card: ComponentChatCard, execution: CJ, resources: [String], now: Date = .now) -> Self? {
        guard execution["adapter"] == .string("host"), execution["capability"] == .string("service"),
              execution["action"] == .string("read"), execution["profile"]?["id"] == .string("rss"),
              ["find", "extract"].contains(card.operation), let expiry = card.expires, expiry > now,
              let address = card.rows.first(where: { $0["source"] != nil })?["source"]?.stringValue,
              resources.contains(address), let origin = ComponentDestination(address) else { return nil }
        let articles = card.rows.compactMap { row -> ChatSourceEvidence.Article? in
            guard let title = row["items.title"]?.stringValue, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  title.utf8.count <= 2048, ComponentContentText.safe(title, multiline: false) else { return nil }
            let link = row["items.link"]?.stringValue ?? ""
            let domain = ComponentDestination(link)?.domain ?? origin.domain
            let published = row["items.date"]?.stringValue.flatMap { try? Date($0, strategy: .iso8601) }
            return .init(title: title, domain: domain, published: published)
        }
        guard (1...5).contains(articles.count) else { return nil }
        return Self(domain: origin.domain, articles: articles, expires: expiry)
    }
}
