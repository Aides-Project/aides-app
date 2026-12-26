import AidesCore
import CryptoKit
import Foundation

/// Never project Reader note/highlight rows, raw files, summaries or source HTML.
/// A version is tied to the account generation and the fields being edited,
/// even if the provider issues two updates in the same second.
struct ReaderDocument: Sendable {
    let id: String
    let updated: String
    let version: String
    let location: String
    let tags: [String]
    let canRetag: Bool
    let sourceURL: String?
    let row: [String:CJ]

    static func validID(_ raw: String) -> Bool {
        raw.wholeMatch(of: /[A-Za-z0-9_-]{1,96}/) != nil
    }

    static func date(_ raw: String) throws -> Date {
        guard raw.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})/) != nil,
              let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: raw.contains(".")).parse(raw)
        else { throw ComponentAdapterError.invalid }
        return date
    }

    static func plain(_ text: String, max: Int) -> Bool {
        text.utf8.count <= max && !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func names(_ field: String) throws -> [String] {
        if field.isEmpty { return [] }
        let values = field.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard plain(field, max: 768), values.count <= 32,
              Set(values.map { $0.lowercased() }).count == values.count,
              values.allSatisfy({ !$0.isEmpty && plain($0, max: 100) }) else { throw ComponentAdapterError.invalid }
        return values
    }

    /// Only the string is sent to Reader. Aides never follows the URL.
    static func link(_ raw: String) throws -> String {
        guard plain(raw, max: 2048), !raw.contains("\\"), !raw.contains(" "),
              let url = URLComponents(string: raw, encodingInvalidCharacters: false),
              url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased(), host.utf8.count <= 253,
              host.wholeMatch(of: /([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?[.])+[a-z]{2,63}/) != nil,
              ![".local", ".internal", ".localhost", ".lan", ".home", ".arpa", ".onion"].contains(where: host.hasSuffix),
              !(url.queryItems ?? []).contains(where: { item in
                  ["token","password","secret","signature","credential","apikey","api_key","api-key","sig","auth","code","key"]
                      .contains(where: { item.name.lowercased().hasSuffix($0) })
              }) else { throw ComponentAdapterError.invalid }
        return raw
    }

    init?(_ value: CJ, generation: UUID) throws {
        guard let key = value["id"]?.stringValue, Self.validID(key),
              let category = value["category"]?.stringValue,
              category.wholeMatch(of: /[a-zA-Z0-9_-]{1,48}/) != nil,
              let stamp = value["updated_at"]?.stringValue else { throw ComponentAdapterError.invalid }
        _ = try Self.date(stamp)
        if category == "note" || category == "highlight" || (value["parent_id"] ?? .null) != .null { return nil }
        guard let place = value["location"]?.stringValue,
              place.wholeMatch(of: /[a-zA-Z0-9_-]{1,48}/) != nil,
              let labels = value["tags"]?.objectValue else { throw ComponentAdapterError.invalid }
        let names = try labels.map { tag, detail in
            let name = detail["name"]?.stringValue ?? detail.stringValue ?? tag
            guard !name.isEmpty, Self.plain(name, max: 1024) else { throw ComponentAdapterError.invalid }
            return name
        }.sorted()
        let joined = names.joined(separator: ", ")
        let title = value["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let identity = [generation.uuidString, key, stamp, category, place, title] + names
        let hash = SHA256.hash(data: try JSONEncoder().encode(identity)).map { String(format: "%02x", $0) }.joined()
        let editable = (try? Self.names(joined)) == names
        let display = joined.utf8.count <= 768 ? joined : String(joined.unicodeScalars.prefix(180)) + "…"
        // Prefer a validated provider permalink. Synthesize only the known
        // Reader destination, never expose an untrusted URL as a Reader link.
        let supplied = value["url"]?.stringValue ?? ""
        let approved = ["new", "later", "archive", "feed", "shortlist"].map { "https://read.readwise.io/\($0)/read/\(key)" }
        let url = approved.contains(supplied) ? supplied : "https://read.readwise.io/read/" + key
        id = key
        updated = stamp
        location = place
        tags = names
        sourceURL = value["source_url"]?.stringValue
        version = hash
        canRetag = editable
        row = ["id":.string(key), "version":.string(hash), "updatedAt":.string(stamp),
               "source":.string("Readwise Reader"), "category":.string(category), "location":.string(place),
               "tags":.string(display), "editable":.bool(editable), "url":.string(url),
               "title":.string(title.isEmpty ? key : String(title.unicodeScalars.prefix(200)))]
    }
}

struct ReaderPage: Sendable {
    let documents: [ReaderDocument]
    let total: Int
    let skipped: Int
    let next: String?

    static func validCursor(_ value: String) -> Bool {
        value.wholeMatch(of: /[a-zA-Z0-9._=+-]{1,512}/) != nil
    }

    init(_ json: CJ, generation: UUID, limit: Int) throws {
        guard let results = json["results"]?.arrayValue, results.count <= limit,
              let count = json["count"]?.intValue, count >= results.count,
              let cursor = json["nextPageCursor"] else { throw ComponentAdapterError.invalid }
        total = count
        if cursor == .null || cursor == .string("") { next = nil }
        else {
            guard let raw = cursor.stringValue, Self.validCursor(raw) else { throw ComponentAdapterError.invalid }
            next = raw
        }
        documents = try results.compactMap { try ReaderDocument($0, generation: generation) }
        skipped = results.count - documents.count
    }

    static func query(_ input: CJ, limit: Int) throws -> [URLQueryItem] {
        var items = [URLQueryItem(name:"limit", value:String(limit))]
        for key in ["id","tag","location","updatedAfter","pageCursor"] {
            guard let value = input[key]?.stringValue, !value.isEmpty else { continue }
            switch key {
            case "id": guard ReaderDocument.validID(value) else { throw ComponentAdapterError.invalid }
            case "tag": guard ReaderDocument.plain(value,max:100) else { throw ComponentAdapterError.invalid }
            case "location":
                if value == "all" { continue }
                guard ["new","later","shortlist","archive","feed"].contains(value) else { throw ComponentAdapterError.invalid }
            case "updatedAfter": _ = try ReaderDocument.date(value)
            case "pageCursor": guard validCursor(value) else { throw ComponentAdapterError.invalid }
            default: throw ComponentAdapterError.invalid
            }
            items.append(URLQueryItem(name:key, value:value))
        }
        if items.contains(where: { $0.name == "id" }), items.count != 2 { throw ComponentAdapterError.invalid }
        return items
    }
}
