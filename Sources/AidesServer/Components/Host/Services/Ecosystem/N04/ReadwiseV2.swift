import AidesCore
import Foundation

/// The token belongs to a whole personal library. Arbitrary sub-library
/// selectors would imply isolation the upstream service cannot enforce.
struct ReadwiseV2: Sendable {
    let exchange: @Sendable (ServiceCommand, [String], [URLQueryItem]) async throws -> ServiceResponse

    static func number(_ value: CJ?) throws -> String {
        guard let id = value?.intValue, (1...9_007_199_254_740_991).contains(id)
        else { throw ComponentAdapterError.invalid }
        return String(id)
    }

    static func number(_ value: String) throws -> String {
        guard let id = Int(value), id > 0, id <= 9_007_199_254_740_991, String(id) == value
        else { throw ComponentAdapterError.invalid }
        return value
    }

    static func time(_ value: String) throws -> Date {
        guard value.utf8.count <= 40, value.wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{1,9})?(Z|[+-]\d\d:\d\d)/) != nil,
              let date = try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains(".")))
        else { throw ComponentAdapterError.invalid }
        return date
    }

    func verify() async throws {
        let response = try await exchange(.get, ["auth"], [])
        try Self.check(response)
        guard response.status == 204 else { throw ComponentAdapterError.denied }
    }

    static func check(_ response: ServiceResponse) throws {
        switch response.status {
        case 402: throw ReadwiseIssue.subscription
        case 401, 403: throw ReadwiseIssue.restricted
        case 429: throw ReadwiseIssue.throttled(min(86_400, max(1, response.retryAfter ?? 60)))
        case 500...599: throw ReadwiseIssue.unavailable
        default: try response.requireSuccess()
        }
    }

    static func decode(_ response: ServiceResponse) throws -> CJ {
        try check(response)
        guard response.status == 200 else { throw ComponentAdapterError.invalid }
        return try ComponentJSONDocument.decode(response.body, path: "readwise", unsignedNumberKeys: ["id","book_id","user_book_id"])
    }

    static func result(_ rows: [CJ], status: String? = nil, next: String? = nil, retry: Int? = nil) -> CJ {
        var value: [String:CJ] = [
            "source": .string("Readwise"), "resource": .string("library"),
            "asOf": .string(Date.now.ISO8601Format()),
            "status": .string(status ?? (next != nil ? "partial" : rows.isEmpty ? "empty" : "ok")),
            "items": .array(rows)
        ]
        if let next { value["next"] = .string(next) }
        if let retry { value["retryAfter"] = .int(retry) }
        return .object(value)
    }

    /// Bound by encoded bytes, including escapes. Never seed an editor from
    /// truncated text. Long notes remain accessible at their original link.
    static func clip(_ value: String, _ bytes: Int) -> String {
        let encoded = (try? JSONEncoder().encode(value).count) ?? Int.max
        if encoded <= bytes { return value }
        let prefix = String(decoding: value.utf8.prefix(bytes / 6 - 2), as: UTF8.self)
        return prefix + "…"
    }

    static func project(_ row: CJ, book: Bool = false) throws -> CJ {
        let id = try number(row["id"]), version = try row.field("updated")
        _ = try time(version)
        guard row["is_deleted"] != .bool(true), row["is_discard"] != .bool(true) else { throw ComponentAdapterError.denied }
        let tags = try (row["tags"]?.arrayValue ?? []).map { try $0.field("name") }.joined(separator: ", ")
        let url = "https://readwise.io/" + (book ? "bookreview/" : "open/") + id
        var fields: [String:CJ] = [
            "id": .string(id), "version": .string(version), "tags": .string(clip(tags, 280)),
            "url": .string(url)
        ]
        if book {
            fields["title"] = .string(clip(try row.field("title"), 600))
            fields["author"] = .string(clip(row["author"]?.text ?? "", 320))
            fields["source"] = .string(clip(row["source"]?.text ?? "", 128))
        } else {
            let raw = try row.field("text"), note = row["note"]?.text ?? ""
            guard row["note"] == .null || row["note"]?.stringValue != nil else { throw ComponentAdapterError.invalid }
            let text = clip(raw, 1_200), preview = clip(note, 900)
            fields["text"] = .string(text)
            fields["book"] = .string(try number(row["book_id"]))
            fields["note"] = .string(preview)
            fields["editable"] = .bool(note == preview && text == raw)
            fields["position"] = .string(clip([row["location_type"]?.stringValue, row["location"]?.intValue.map(String.init)]
                .compactMap { $0 }.joined(separator: " "), 80))
            fields["date"] = .string(row["highlighted_at"]?.stringValue ?? "")
            if let date = fields["date"]?.stringValue, !date.isEmpty { _ = try time(date) }
        }
        return .object(fields)
    }

    func list(_ input: CJ, books: Bool) async throws -> CJ {
        func filter(_ name: String, limit: Int = 120) throws -> String? {
            let value = (input[name]?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.utf8.count <= limit, value.rangeOfCharacter(from: .controlCharacters) == nil
            else { throw ComponentAdapterError.invalid }
            return value.isEmpty ? nil : value
        }
        let page = try Self.number(filter("page", limit: 6) ?? "1")
        var query = [URLQueryItem(name: "page_size", value: "8"), .init(name: "page", value: page)]
        if books {
            if let source = try filter("source") { query.append(.init(name: "source", value: source)) }
        } else {
            if let book = try filter("book") { query.append(.init(name: "book_id", value: try Self.number(book))) }
            let after = try filter("after"), before = try filter("before")
            if let after, let before, try Self.time(after) >= Self.time(before) { throw ComponentAdapterError.invalid }
            for (name, date) in [("highlighted_at__gt", after), ("highlighted_at__lt", before)] {
                if let date {
                    _ = try Self.time(date)
                    query.append(.init(name: name, value: date))
                }
            }
        }
        let tag = try filter("tag")
        let response = try await exchange(.get, [books ? "books" : "highlights"], query)
        let data = try Self.decode(response)
        guard let rows = data["results"]?.arrayValue, rows.count <= 8,
              data["next"] == .null || data["next"]?.stringValue != nil,
              let pageNumber = Int(page) else { throw ComponentAdapterError.invalid }
        var seen = Set<String>()
        let items = try rows.compactMap { row -> CJ? in
            let id = try Self.number(row["id"])
            guard seen.insert(id).inserted else { throw ComponentAdapterError.invalid }
            if row["is_deleted"] == .bool(true) || row["is_discard"] == .bool(true) { return nil }
            if let tag, row["tags"]?.list.contains(where: { $0["name"]?.text.localizedCaseInsensitiveCompare(tag) == .orderedSame }) != true { return nil }
            let item = try Self.project(row, book: books)
            if !books, let book = try filter("book"), item["book"] != .string(book) { throw ComponentAdapterError.invalid }
            return item
        }
        // Never follow provider URLs or re-send credentials to their targets.
        return Self.result(items, next: data["next"] == .null ? nil : String(pageNumber + 1))
    }

    func detail(_ id: String) async throws -> CJ {
        let response = try await exchange(.get, ["highlights", try Self.number(id)], [])
        guard response.status != 404 else { throw ComponentAdapterError.conflict }
        let raw = try Self.decode(response)
        guard try Self.number(raw["id"]) == id else { throw ComponentAdapterError.invalid }
        return raw
    }

    func review(now: Date = .now) async throws -> CJ {
        let response = try await exchange(.get, ["review"], [])
        if response.status == 404 { return Self.result([]) }
        let value = try Self.decode(response)
        guard let complete = value["review_completed"]?.boolValue, let rows = value["highlights"]?.arrayValue
        else { throw ComponentAdapterError.invalid }
        if complete || rows.isEmpty { return Self.result([]) }
        let index = max(0, Int(now.timeIntervalSince1970 / 3600)) % rows.count
        let row = rows[index], id = try Self.number(row["id"])
        // Daily Review may lag a deletion. Recheck one live highlight before display.
        let live: CJ
        do { live = try await detail(id) }
        catch ComponentAdapterError.conflict { return Self.result([], status: "stale") }
        if live["is_deleted"] == .bool(true) || live["is_discard"] == .bool(true) {
            return Self.result([], status: "stale")
        }
        let item = try Self.project(live)
        return Self.result([.object(["id": .string(id), "title": .string(Self.clip(try row.field("title"), 240)),
                                    "text": .string(Self.clip(try item.field("text"), 420)),
                                    "version": .string(try item.field("version")), "url": .string(try item.field("url"))])])
    }
}

enum ReadwiseIssue: Error, Equatable {
    case subscription, restricted, throttled(Int), unavailable
}
