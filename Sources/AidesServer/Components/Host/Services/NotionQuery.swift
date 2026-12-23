import AidesCore
import Foundation

/// The client receives only an opaque handle. No arbitrary remote cursor or
/// unobserved page ID from a form or model can be used to access a record.
actor NotionReferences {
    static let shared = NotionReferences()
    struct Page: Sendable {
        let cursor: String
        let seen: Set<String>
        let cursors: Set<String>
    }
    private struct Entry {
        let scope: String
        let page: Page?
        let expiry = ContinuousClock.now + .seconds(900)
    }
    private var entries = [String:Entry]()

    func remember(_ key: String, scope: String, page: Page? = nil) {
        if entries.count >= 2048 {
            entries = entries.filter { $0.value.expiry > .now }
            if entries.count >= 2048, let oldest = entries.min(by: { $0.value.expiry < $1.value.expiry }) {
                entries.removeValue(forKey: oldest.key)
            }
        }
        entries[key] = Entry(scope: scope, page: page)
    }

    func resolve(_ key: String, scope: String) throws -> Page? {
        guard let entry = entries[key], entry.scope == scope, entry.expiry > .now
        else { throw ComponentAdapterError.denied }
        return entry.page
    }
}

extension NotionAPI {
    func scope() throws -> String {
        let account = try session.principal(), request = session.request
        return try TaskBasis.fingerprint(["Notion 2025-09-03", try TaskBasis.fingerprint(account),
            try TaskBasis.fingerprint(request.binding), request.caller, request.device.uuidString, resource])
    }

    struct Field {
        let id, name, type: String
        func encode(_ text: String, filter: Bool = false) throws -> CJ {
            if type == "checkbox" {
                guard ["true","false"].contains(text) else { throw ComponentAdapterError.invalid }
                let value = CJ.bool(text == "true")
                return filter ? .object(["equals":value]) : value
            }
            guard (1...2000).contains(text.utf16.count) else { throw ComponentAdapterError.invalid }
            if filter { return .object(["contains":.string(text)]) }
            return .array([.object(["type":.string("text"),"text":.object(["content":.string(text)])])])
        }
    }

    func field(_ data: CJ, defaultTitle: Bool = false) throws -> Field {
        let fields = try schema(data)
        let property = optional("property"), name = optional("name"), type = optional("type")
        let selected: CJ?
        if defaultTitle && property == nil && type == nil && name == nil {
            selected = fields.first { $0["type"] == .string("title") }
        } else {
            guard let property, let name, let type else { throw ComponentAdapterError.invalid }
            selected = fields.first {
                $0["id"] == .string(property) && $0["title"] == .string(name) && $0["type"] == .string(type)
            }
        }
        guard let selected else { throw ComponentAdapterError.conflict }
        return try Field(id: selected.field("id"), name: selected.field("title"), type: selected.field("type"))
    }

    func record(_ page: CJ, field: Field, expected: String? = nil, metadata: Bool = false) throws -> CJ {
        let id = try validate(page, "page", expected: expected)
        guard let database, let parent = page["parent"], parent["type"] == .string("data_source_id"),
              parent["data_source_id"] == .string(root), parent["database_id"] == .string(database)
        else { throw ComponentAdapterError.denied }
        guard let item = page["properties"]?[field.name], item["id"] == .string(field.id),
              item["type"] == .string(field.type), let raw = item[field.type]
        else { throw ComponentAdapterError.conflict }
        let value: String
        let editable: Bool
        if field.type == "checkbox" {
            guard let flag = raw.boolValue else { throw ComponentAdapterError.invalid }
            value = String(flag)
            editable = true
        } else {
            guard raw.arrayValue != nil else { throw ComponentAdapterError.invalid }
            value = plain(raw)
            editable = simple(raw)
        }
        let output = row(id, title: title(page), type: field.type, version: try page.field("last_edited_time"),
                         value: value, editable: editable)
        guard metadata, var fields = output.objectValue else { return output }
        fields["property"] = .string(field.id)
        fields["name"] = .string(field.name)
        return .object(fields)
    }

    func query() async throws -> CJ {
        let data = try await source(), field = try field(data, defaultTitle: true)
        var body: [String:CJ] = [
            "page_size": .int(20),
            "sorts": .array([.object(["timestamp":.string("last_edited_time"),"direction":.string("descending")])])
        ]
        if let text = optional("value") {
            body["filter"] = .object(["property":.string(field.id), field.type:try field.encode(text, filter: true)])
        }
        let scope = try scope()
        let key = try TaskBasis.fingerprint([scope, field.id, field.name, field.type, try TaskBasis.fingerprint(body)])
        var seen = Set<String>(), cursors = Set<String>()
        if let token = optional("cursor") {
            guard let page = try await NotionReferences.shared.resolve(token, scope: key)
            else { throw ComponentAdapterError.denied }
            seen = page.seen
            cursors = page.cursors
            body["start_cursor"] = .string(page.cursor)
        }
        let raw = try await send(["data_sources", root, "query"], command: .notionQuery(.object(body)))
        let (items, cursor) = try list(raw, limit: 20)
        var rows: [CJ] = []
        for item in items {
            let row = try record(item, field: field, metadata: true)
            let id = try row.field("id")
            guard seen.insert(id).inserted else { throw ComponentAdapterError.conflict }
            rows.append(row)
        }
        var next: String?
        if let cursor {
            guard cursors.insert(try TaskBasis.fingerprint(cursor)).inserted else { throw ComponentAdapterError.conflict }
            if cursors.count < 20 {
                let token = UUID().uuidString.lowercased()
                await NotionReferences.shared.remember(token, scope: key,
                    page: .init(cursor: cursor, seen: seen, cursors: cursors))
                next = token
            }
        }
        for row in rows {
            await NotionReferences.shared.remember(scope + (try row.field("id")), scope: scope)
        }
        return result(rows, status: cursor != nil && next == nil ? "partial" : nil,
                      path: resource + " / " + plain(data["title"]), version: try data.field("last_edited_time"),
                      next: next)
    }
}
