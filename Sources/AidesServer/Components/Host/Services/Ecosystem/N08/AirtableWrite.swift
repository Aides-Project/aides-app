import AidesCore
import Foundation

extension AirtableAPI {
    /// No conditional PATCH is offered by Airtable. Check the actual role,
    /// field schema and row before every single approved cell change.
    func writableRole() async throws {
        var cursor: String?
        var seen = Set<String>()
        for _ in 0..<16 {
            let query = cursor.map { [URLQueryItem(name:"offset", value:$0)] } ?? []
            let page = try await send(.get, ["meta","bases"], query)
            guard let bases = page["bases"]?.arrayValue else { throw ComponentAdapterError.invalid }
            let matches = bases.filter { $0["id"] == .string(scope.base) }
            if let base = matches.first {
                guard matches.count == 1,
                      ["edit","create","owner"].contains(try base.field("permissionLevel"))
                else { throw ComponentAdapterError.denied }
                return
            }
            let next = try Self.offset(page["offset"])
            guard !next.isEmpty, seen.insert(next).inserted else { throw ComponentAdapterError.denied }
            cursor = next
        }
        throw ComponentAdapterError.limit
    }

    func write(create: Bool) async throws -> CJ {
        try await writableRole()
        let grid = try await grid()
        guard input["schema"] == .string(grid.schema) else { throw ComponentAdapterError.conflict }
        let key = try input.field("field")
        let field = try grid.field(key)
        let clear = input["clear"] == .bool(true)
        let text = input["value"]?.text ?? ""
        guard !create || !clear else { throw ComponentAdapterError.invalid }
        let value = try grid.encode(text, field:field, clear:clear)
        let linked = field["type"] == .string("multipleRecordLinks")
        let id = create ? "" : try input.field("id")
        var record: [String:CJ] = ["fields":.object([key:value])]
        if !create {
            guard let old = try await find(grid,id),
                  input["version"] == .string(try grid.version(old)),
                  input["before"] == .string(try grid.preview(old)) else { throw ComponentAdapterError.conflict }
            if linked {
                let previous = old["fields"]?[key] ?? .array([])
                guard let entries = previous.arrayValue, previous.strings.count == entries.count else {
                    throw ComponentAdapterError.denied
                }
                try await validateLinks(grid, ids:previous.strings)
            }
            record["id"] = .string(id)
        }
        if linked { try await validateLinks(grid, ids:value.strings) }
        let body = CJ.object(["records":.array([.object(record)]), "typecast":.bool(false),
                              "returnFieldsByFieldId":.bool(true)])
        let ack = try await send(create ? .post(body) : .patch(body), [scope.base,scope.table], [])
        func matches(_ row: CJ) -> Bool {
            guard let fields = row["fields"]?.objectValue else { return false }
            let actual = fields[key]
            if value == actual { return true }
            if actual == nil { return clear || value == .bool(false) }
            if field["type"] == .string("dateTime"), let actual = actual?.stringValue {
                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
                guard let date = iso.date(from:actual) else { return false }
                return date == ISO8601DateFormatter().date(from:text)
            }
            return false
        }
        guard let records = ack["records"]?.arrayValue, records.count == 1, let receipt = records.first,
              let confirmed = receipt["id"]?.stringValue, AirtableScope.valid(confirmed,"rec"),
              create || confirmed == id, matches(receipt) else { throw ComponentAdapterError.unknown }
        let refreshed = try await self.grid()
        guard refreshed.schema == grid.schema else { throw ComponentAdapterError.unknown }
        let current = try await find(refreshed, confirmed)
        if let current, !matches(current) { throw ComponentAdapterError.unknown }
        // Never escape the authorized view to look for a filtered-out record.
        let status = current == nil ? "acknowledgedOutsideView" : "verified"
        return try grid.result([.object([
            "id":.string(confirmed), "field":.string(key), "after":.string(text),
            "before":.string(input["before"]?.text ?? ""), "status":.string(status)
        ])], status:status)
    }

    private func validateLinks(_ grid: AirtableGrid, ids: [String]) async throws {
        if ids.isEmpty { return }
        let matches = try await list(grid, ids:ids)
        guard matches.rows.count == ids.count else { throw ComponentAdapterError.denied }
    }
}
