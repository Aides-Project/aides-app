import AidesCore
import Foundation

/// A personal token has full-account power at Raindrop. Reject all implicit
/// roots, including All (0), Unsorted (-1) and Trash (-99).
enum RaindropValues {
    static func identifier(_ value: String?) throws -> Int {
        guard let value, let number = Int(value), String(number) == value,
              (1...9_007_199_254_740_991).contains(number) else { throw ComponentAdapterError.invalid }
        return number
    }

    static func page(_ input: CJ) throws -> Int {
        let raw = input["page"]?.stringValue ?? ""
        if raw.isEmpty { return 0 }
        guard let index = Int(raw), String(index) == raw, (0...999999).contains(index)
        else { throw ComponentAdapterError.invalid }
        return index
    }

    static func singleLine(_ value: String, limit: Int) throws -> String {
        guard value.utf8.count <= limit,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw ComponentAdapterError.invalid }
        return value
    }

    static func timestamp(_ value: String) throws -> String {
        guard value.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})/) != nil,
              (try? Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains(".")).parse(value)) != nil
        else { throw ComponentAdapterError.invalid }
        return value
    }

    static func tags(_ raw: String) throws -> [String] {
        if raw.isEmpty { return [] }
        _ = try singleLine(raw, limit: 512)
        let tags = try raw.components(separatedBy: ",").map {
            try singleLine($0.trimmingCharacters(in: .whitespaces), limit: 80)
        }
        guard tags.count <= 24, Set(tags.map { $0.lowercased() }).count == tags.count
        else { throw ComponentAdapterError.invalid }
        return tags
    }

    /// The original spelling, query order and fragment are significant. This
    /// URL is data only, never an endpoint, redirect, page fetch or cover.
    static func link(_ raw: String, saving: Bool) throws -> String {
        _ = try singleLine(raw, limit: 2048)
        guard !raw.contains("\\"), let parts = URLComponents(string: raw, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || (!saving && scheme == "http"),
              parts.user == nil, parts.password == nil, parts.port == nil,
              let host = parts.host?.lowercased(), host.utf8.count <= 253,
              host.wholeMatch(of: /([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?[.])+[a-z]{2,63}/) != nil,
              ![".local",".internal",".localhost",".home",".lan",".arpa",".onion"].contains(where: host.hasSuffix),
              let decoded = raw.removingPercentEncoding, decoded.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw ComponentAdapterError.invalid }
        let sensitive = ["token","password","secret","signature","credential","apikey","api_key","api-key","sig","auth","code","key"]
        for item in (parts.queryItems ?? []) + (URLComponents(string: "?" + (parts.percentEncodedFragment ?? ""))?.queryItems ?? []) {
            guard !sensitive.contains(where: item.name.lowercased().hasSuffix) else { throw ComponentAdapterError.invalid }
        }
        return raw
    }
}

struct RaindropBookmark: Sendable {
    let id: Int
    let collection: Int
    let title: String
    let link: String
    let tags: [String]
    let updated: String
    let version: String

    init(_ row: CJ, collection: Int, generation: UUID) throws {
        guard row["collection"]?["$id"]?.intValue == collection else { throw ComponentAdapterError.denied }
        guard let id = row["_id"]?.intValue, (1...9_007_199_254_740_991).contains(id),
              let rawTitle = row["title"]?.stringValue, let rawTags = row["tags"]?.arrayValue
        else { throw ComponentAdapterError.invalid }
        self.id = id
        self.collection = collection
        self.link = try RaindropValues.link(row.field("link"), saving: false)
        self.title = rawTitle.isEmpty ? "" : try RaindropValues.singleLine(rawTitle, limit: 1000)
        self.updated = try RaindropValues.timestamp(row.field("lastUpdate"))
        let names = rawTags.compactMap(\.stringValue)
        // Only expose complete, losslessly editable tag lists. Never
        // turn an incomplete preview into a replace-all operation.
        guard names.count == rawTags.count, try RaindropValues.tags(names.joined(separator: ",")) == names
        else { throw ComponentAdapterError.invalid }
        self.tags = names
        // Protect against stale selection across same-name accounts, moves
        // and multiple tag changes in a single provider clock tick.
        let identity = [generation.uuidString, String(collection), String(id), updated, link, title] + names.sorted()
        self.version = ComponentAdapterHost.digest(try JSONEncoder().encode(identity))
    }

    var projection: CJ {
        .object(["id":.string(String(id)), "collection":.string(String(collection)), "source":.string("Raindrop.io"),
                 "title":.string(title), "link":.string(link), "tags":.string(tags.joined(separator: ",")),
                 "updated":.string(updated), "version":.string(version)])
    }
}
