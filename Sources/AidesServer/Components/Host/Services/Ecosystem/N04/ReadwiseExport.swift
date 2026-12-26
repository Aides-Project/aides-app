import AidesCore
import Foundation

extension ReadwiseV2 {
    /// Keep the start of the *first* page through continuation and restart.
    /// overlap protects strict updatedAfter comparisons and same-second edits.
    /// The durable inventory has identifiers and versions only, never excerpts.
    func export(_ cursor: ServiceSyncCursor, committed: [String:CJ], now: Date = .now) async throws -> ServiceSyncPage {
        var query = [URLQueryItem(name: "includeDeleted", value: "true")]
        if let baseline = cursor.baseline {
            _ = try Self.time(baseline)
            query.append(.init(name: "updatedAfter", value: baseline))
        }
        let watermark: String
        if let next = cursor.next {
            let parts = next.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[1].isEmpty else { throw ComponentAdapterError.invalid }
            watermark = String(parts[0])
            _ = try Self.time(watermark)
            query.append(.init(name: "pageCursor", value: String(parts[1])))
        } else {
            watermark = now.addingTimeInterval(-5).ISO8601Format()
        }
        let response = try await exchange(.get, ["export"], query)
        if cursor.next != nil && [400, 410].contains(response.status) { return .expired }
        let page = try Self.decode(response)
        guard let books = page["results"]?.arrayValue, books.count <= 2048,
              page["nextPageCursor"] == .null || page["nextPageCursor"]?.stringValue != nil
        else { throw ComponentAdapterError.invalid }
        var changes: [SyncChange] = []
        var seen = Set<String>()
        for book in books {
            let source = try Self.number(book["user_book_id"])
            guard let removed = book["is_deleted"]?.boolValue else { throw ComponentAdapterError.invalid }
            if removed {
                for (key, prior) in committed where prior["book"] == .string(source) {
                    changes.append(.delete(key))
                }
                continue
            }
            guard let highlights = book["highlights"]?.arrayValue, highlights.count <= 2048
            else { throw ComponentAdapterError.invalid }
            for row in highlights {
                let id = try Self.number(row["id"])
                guard let deleted = row["is_deleted"]?.boolValue, seen.insert(id).inserted,
                      row["book_id"] == nil || (try? Self.number(row["book_id"])) == source
                else { throw ComponentAdapterError.invalid }
                if deleted || row["is_discard"] == .bool(true) {
                    changes.append(.delete(id))
                    continue
                }
                let updated = try row.field("updated_at")
                let latest = try Self.time(updated)
                if let prior = committed[id]?["version"]?.stringValue, try Self.time(prior) > latest { continue }
                changes.append(.upsert(id, .object(["book": .string(source), "version": .string(updated)])))
            }
        }
        if let token = page["nextPageCursor"]?.stringValue {
            guard !token.isEmpty, token.utf8.count <= 4000, !token.contains("://"),
                  token.rangeOfCharacter(from: .controlCharacters) == nil else { throw ComponentAdapterError.invalid }
            return .page(changes, next: watermark + "#" + token, baseline: nil)
        }
        return .page(changes, next: nil, baseline: watermark)
    }
}
