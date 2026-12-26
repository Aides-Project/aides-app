import AidesCore
import Foundation

/// A reviewed MCP tool shape is required before enabling this adapter. Only
/// the host chooses the method, object type, projection, filters and offset.
struct HubSpotCRM: Sendable {
    enum Tool: Sendable { case schema, search, objects }
    let scope: HubSpotScope
    let read: @Sendable (Tool, [String: CJ]) async throws -> CJ

    var activityChecks = false

    static let activities = ["calls", "meetings", "notes", "emails"]

    // Flags are optional in the reviewed tool shapes. Only an absent flag
    // or an explicit JSON false clears it. Null, 0 and "false" are not proof.
    private static func clear(_ row: CJ, _ flags: [String]) -> Bool {
        flags.allSatisfy { row[$0] == nil || row[$0] == .bool(false) }
    }

    private static func visible(_ row: CJ) -> Bool {
        row.objectValue != nil && row["error"] == nil && row["errors"] == nil &&
            clear(row, ["sensitive", "archived", "isError"]) &&
            (row["success"] == nil || row["success"] == .bool(true)) && row["status"] != .string("error")
    }

    private static func complete(_ row: CJ) -> Bool {
        clear(row, ["partial", "redacted", "truncated", "incomplete"])
    }

    struct Access {
        let types: [String: CJ]
        let sensitive: Bool

        init(_ body: CJ) throws {
            guard let rows = body["objectTypes"]?.arrayValue, rows.count <= 512,
                  HubSpotCRM.visible(body), HubSpotCRM.complete(body),
                  body["sensitiveDataEnabled"] == nil || body["sensitiveDataEnabled"]?.boolValue != nil
            else { throw ComponentAdapterError.denied }
            var result: [String: CJ] = [:]
            for row in rows {
                let name = try row.field("name")
                guard result[name] == nil else { throw ComponentAdapterError.invalid }
                result[name] = row
            }
            types = result
            sensitive = body["sensitiveDataEnabled"] != .bool(false)
        }

        func canRead(_ name: String) -> Bool {
            guard let type = types[name], type["canRead"] == .bool(true),
                  HubSpotCRM.visible(type), HubSpotCRM.complete(type) else { return false }
            return !(sensitive && HubSpotCRM.activities.contains(name))
        }

        func full(_ name: String) -> Bool {
            canRead(name) && types[name]?["readAccess"] == .string("ALL")
        }

        func pipelines() throws -> [CJ] {
            guard canRead("deals"), let rows = types["deals"]?["pipelines"]?.arrayValue, rows.count <= 100
            else { throw ComponentAdapterError.denied }
            return try HubSpotCRM.catalog(rows, pipeline: nil)
        }

        func stages(_ pipeline: String) throws -> [CJ] {
            guard try pipelines().contains(where: { $0["id"] == .string(pipeline) }),
                  let item = types["deals"]?["pipelines"]?.list.first(where: { $0["id"] == .string(pipeline) }),
                  let rows = item["stages"]?.arrayValue, rows.count <= 100 else { throw ComponentAdapterError.denied }
            return try HubSpotCRM.catalog(rows, pipeline: pipeline)
        }
    }

    static func catalog(_ rows: [CJ], pipeline: String?) throws -> [CJ] {
        var seen = Set<String>()
        return try rows.compactMap { row in
            if row["archived"] == .bool(true) { return nil }
            guard visible(row), complete(row) else { throw ComponentAdapterError.denied }
            let id = try row.field("id")
            guard HubSpotScope.key(id), seen.insert(id).inserted else { throw ComponentAdapterError.invalid }
            var item: [String: CJ] = ["id": .string(id), "title": .string(try label(row["label"]) ?? id)]
            if let pipeline { item["pipeline"] = .string(pipeline) }
            return .object(item)
        }
    }

    static func label(_ field: CJ?) throws -> String? {
        guard let field, field != .null, field != .string("") else { return nil }
        guard let value = field.stringValue, value.utf8.count <= 512,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { throw ComponentAdapterError.invalid }
        // Do not promote links, e-mail addresses or credentials to row titles.
        if value.contains("@") || value.contains("://") ||
            value.range(of: #"(?i)(bearer\s|token[=:]|password[=:]|cookie:|api[_-]?key[=:])"#,
                        options: .regularExpression) != nil { return nil }
        return value
    }

    static func id(_ row: CJ) throws -> String {
        let id = try row.field("id")
        guard HubSpotScope.record(id), visible(row), complete(row),
              let fields = row["properties"], visible(fields), complete(fields)
        else { throw ComponentAdapterError.denied }
        return id
    }

    static func date(_ value: CJ?) throws -> Date? {
        guard let value, value != .null, value != .string("") else { return nil }
        guard let text = value.stringValue else { throw ComponentAdapterError.invalid }
        if text.wholeMatch(of: /[0-9]{13}/) != nil, let ms = Double(text) {
            return Date(timeIntervalSince1970: ms / 1000)
        }
        guard let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains("."))) else { throw ComponentAdapterError.invalid }
        return date
    }

    static func filter(_ property: String, _ op: String, _ value: String) -> CJ {
        .object(["propertyName": .string(property), "operator": .string(op), "value": .string(value)])
    }

    static func milliseconds(_ date: Date) -> String { String(Int64((date.timeIntervalSince1970 * 1000).rounded(.down))) }

    struct Page {
        let rows: [CJ]
        let more: Bool
        let partial: Bool
    }

    func search(_ type: String, fields: [String], filters: [CJ], deal: String? = nil,
                sort: String = "hs_object_id", descending: Bool = false, page: Int = 1,
                limit: Int = 20) async throws -> Page {
        var filters = filters
        if let deal { filters.append(Self.filter("associations.deal", "EQ", deal)) }
        let group = CJ.object(["filters": .array(filters)])
        let order = CJ.object(["propertyName": .string(sort), "direction": .string(descending ? "DESCENDING" : "ASCENDING")])
        var pages = try ServiceOffsetWindow(limit: limit, maxPages: 6)
        var seen = Set<String>()
        for i in 1...page {
            let body = try await read(.search, [
                "objectType": .string(type), "properties": .array(fields.map(CJ.string)),
                "filterGroups": .array([group]), "sorts": .array([order]),
                "limit": .int(limit), "offset": .int(pages.offset)
            ])
            guard Self.visible(body) else { throw ComponentAdapterError.denied }
            guard let rows = body["results"]?.arrayValue, rows.count <= limit,
                  let total = body["total"]?.intValue, total >= 0,
                  body["offset"] == nil || body["offset"] == .int(pages.offset),
                  body["objectType"] == nil || body["objectType"] == .string(type)
            else { throw ComponentAdapterError.invalid }
            for row in rows {
                guard seen.insert(try Self.id(row)).inserted,
                      row["objectType"] == nil || row["objectType"] == .string(type)
                else { throw ComponentAdapterError.conflict }
                if let deal, let claimed = row["dealId"], claimed != .string(deal) { throw ComponentAdapterError.denied }
                if type == "deals", row["properties"]?["pipeline"]?.stringValue != scope.pipeline {
                    throw ComponentAdapterError.denied
                }
            }
            let more = try pages.advance(count: rows.count, total: total)
            let partial = !Self.complete(body)
            if i == page { return Page(rows: rows, more: more, partial: partial) }
            guard more, !partial else { throw ComponentAdapterError.conflict }
        }
        throw ComponentAdapterError.invalid
    }

    func checkDeal(_ id: String, pipeline: String) async throws {
        let body = try await read(.objects, ["objectType": .string("deals"), "objectIds": .array([.string(id)]),
                                             "properties": .array([.string("pipeline")])])
        guard Self.visible(body), Self.complete(body),
              body["objectType"] == nil || body["objectType"] == .string("deals"),
              let rows = body["results"]?.arrayValue, rows.count == 1,
              rows[0]["objectType"] == nil || rows[0]["objectType"] == .string("deals"),
              try Self.id(rows[0]) == id, rows[0]["properties"]?["pipeline"] == .string(pipeline)
        else { throw ComponentAdapterError.denied }
    }

    func link(type: String, id: String) -> CJ {
        .string("https://app.hubspot.com/contacts/" + scope.portal + "/record/" + type + "/" + id)
    }
}
