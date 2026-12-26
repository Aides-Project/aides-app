import AidesCore
import CryptoKit
import Foundation
import os

/// A page is one approved read. Never store a search term, contact the
/// provider speculatively or use the result count as an enumeration budget.
struct MetSearch: Sendable {
    static let inputs: Set<String> = ["query", "departmentId", "dateBegin", "dateEnd", "artistOrCulture",
                                      "medium", "hasImages", "limit", "cursor"]
    private let page: Page
    private let limit: Int
    let query: [URLQueryItem]

    init(input: CJ, authority: [String], expires: Date) throws {
        let invalid = ComponentAdapterError.invalid
        guard let fields = input.objectValue, Self.inputs.isSuperset(of: fields.keys),
              fields.values.allSatisfy({ $0.stringValue != nil }), !authority.isEmpty else { throw invalid }
        var values = fields.compactMapValues(\.stringValue).filter { !$0.value.isEmpty }
        func integer(_ value: String, _ bounds: ClosedRange<Int>) throws -> Int {
            guard let n = Int(value), bounds.contains(n), String(n) == value else { throw invalid }
            return n
        }
        for (field, size) in [("query", 200), ("medium", 160)] {
            if let value = values[field] {
                guard value.utf8.count <= size, value.rangeOfCharacter(from: .controlCharacters) == nil,
                      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw invalid }
            }
        }
        if let department = values["departmentId"] { _ = try integer(department, 1...9999) }
        for key in ["artistOrCulture", "hasImages"] {
            if let value = values[key], !["true", "false"].contains(value) { throw invalid }
        }
        if values["dateBegin"] != nil || values["dateEnd"] != nil {
            guard let begin = values["dateBegin"], let end = values["dateEnd"],
                  try integer(begin, -1_000_000...9999) <= integer(end, -1_000_000...9999) else { throw invalid }
        }
        values["q"] = values.removeValue(forKey: "query")
        guard values["q"] != nil || (values["artistOrCulture"] == nil &&
            ["departmentId", "hasImages", "medium", "dateBegin"].contains(where: { values[$0] != nil }))
        else { throw invalid }
        let cursor = values.removeValue(forKey: "cursor")
        let requested = try integer(values["limit"] ?? "100", 1...500)
        values["limit"] = String(requested)
        let pairs = values.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] }
        let binding = SHA256.hash(data: try JSONEncoder().encode([authority, pairs]))
        page = try Page.resolve(cursor, binding: binding, expires: expires)
        limit = min(requested, 10_000 - page.offset)
        values["limit"] = String(limit)
        values["offset"] = String(page.offset)
        query = values.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    }

    func project(_ response: CJ) throws -> (String, [CJ], [String: CJ]) {
        let invalid = ComponentAdapterError.invalid
        guard let total = response["total"]?.intValue, (0...9_007_199_254_740_991).contains(total),
              let field = response["objectIDs"], field == .null || field.arrayValue != nil,
              field.list.count <= limit, field.list.count <= max(0, total - page.offset) else { throw invalid }
        var seen = page.seen
        var rows: [CJ] = []
        for row in field.list {
            guard let id = row.intValue, (1...9_999_999_999).contains(id) else { throw invalid }
            if seen.insert(id).inserted { rows.append(.object(["objectID": .string(String(id))])) }
        }
        var info: [String: CJ] = ["total": .number(Double(total)), "offset": .number(Double(page.offset)),
                                  "refine": .bool(total > 10_000)]
        // Duplicates count toward the provider offset, never toward new rows.
        let next = page.offset + field.list.count
        if !field.list.isEmpty, next < min(10_000, total) {
            info["next"] = .string(try page.advance(offset: next, total: total, seen: seen))
        }
        let status: String
        if total == 0 && page.offset == 0 { status = "empty" }
        else if field.list.isEmpty || rows.isEmpty || page.total.map({ $0 != total }) == true { status = "partial" }
        else if next == 10_000 && total > next { status = "refine" }
        else { status = "ok" }
        return (status, rows, info)
    }

    /// A short-lived, in-memory continuation retains public numeric IDs for
    /// cross-page deduplication. No metadata or URLs are cached. Every lookup
    /// is pinned to the live purpose, binding generation, caller and filters.
    private struct Page: Sendable {
        static let sessions = OSAllocatedUnfairLock(initialState: [String: Page]())
        let binding: SHA256.Digest
        let expires: Date
        let created = ContinuousClock.now
        var offset = 0
        var total: Int?
        var seen: Set<Int> = []

        static func resolve(_ token: String?, binding: SHA256.Digest, expires: Date) throws -> Page {
            let now = Date.now
            guard expires > now else { throw ComponentAdapterError.denied }
            guard let token else { return Page(binding: binding, expires: min(expires, now.addingTimeInterval(600))) }
            return try sessions.withLock { values in
                values = values.filter { $0.value.expires > now }
                guard token.utf8.count == 36, let entry = values[token], entry.binding == binding else {
                    throw ServiceTransportError.pagination
                }
                return entry
            }
        }

        func advance(offset: Int, total: Int, seen: Set<Int>) throws -> String {
            guard offset > self.offset, expires > .now, offset < 10_000 else { throw ServiceTransportError.pagination }
            let token = UUID().uuidString
            Self.sessions.withLock { values in
                if values.count >= 32, let oldest = values.min(by: { $0.value.created < $1.value.created }) {
                    values.removeValue(forKey: oldest.key)
                }
                values[token] = Page(binding: binding, expires: expires, offset: offset, total: total, seen: seen)
            }
            return token
        }
    }
}
