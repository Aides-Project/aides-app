import AidesCore
import Foundation

struct AirtableAPI: Sendable {
    let scope: AirtableScope
    let generation: UUID
    let input: CJ
    let send: @Sendable (ServiceCommand, [String], [URLQueryItem]) async throws -> CJ

    func grid() async throws -> AirtableGrid {
        let meta = try await send(.get, ["meta","bases",scope.base,"tables"],
                                  [.init(name:"include[]", value:"visibleFieldIds")])
        return try AirtableGrid(scope:scope, generation:generation, metadata:meta)
    }

    func read(_ operation: String) async throws -> CJ {
        let grid = try await grid()
        if operation == "catalog" { return try grid.result(grid.catalog()) }
        if operation == "detail" {
            let id = try input.field("id")
            guard let row = try await find(grid, id) else { throw ComponentAdapterError.conflict }
            var resolved = [String:String]()
            for field in grid.visible where field["type"] == .string("multipleRecordLinks") &&
                grid.writable(field) {
                let key = try field.field("id")
                let linked = row["fields"]?[key]?.strings ?? []
                if !linked.isEmpty, linked.count <= 20 {
                    let targets = try await list(grid, ids:linked)
                    for target in targets.rows {
                        let key = try target.field("id")
                        resolved[key] = try grid.title(target)
                    }
                }
            }
            return try grid.result(grid.cells(row, linked:resolved), version:grid.version(row))
        }
        let page = try await list(grid, summary:operation == "summary")
        return try grid.result(page.rows.map { row in
            .object(["id":.string(try row.field("id")), "title":.string(try grid.title(row)),
                     "cells":.string(try grid.preview(row)), "version":.string(try grid.version(row)),
                     "link":.string("https://airtable.com/" + [scope.base,scope.table,scope.view,try row.field("id")].joined(separator:"/"))])
        }, next:page.next)
    }

    func find(_ grid: AirtableGrid, _ id: String) async throws -> CJ? {
        try await list(grid, ids:[id]).rows.first
    }

    func list(_ grid: AirtableGrid, ids: [String] = [], summary: Bool = false) async throws -> (rows:[CJ], next:String) {
        guard !grid.visible.isEmpty else { throw ComponentAdapterError.denied }
        let count = ids.isEmpty ? (summary ? 4 : 12) : ids.count
        var query = [URLQueryItem]()
        func add(_ key: String, _ value: String) { query.append(.init(name:key,value:value)) }
        add("view", scope.view)
        add("returnFieldsByFieldId", "true")
        add("pageSize", String(count))
        let projection = try grid.visible.map { try $0.field("id") }
        for field in projection { add("fields[]", field) }
        let cursor = input["cursor"]?.text ?? ""
        if !ids.isEmpty {
            guard ids.count <= 20, Set(ids).count == ids.count, ids.allSatisfy({ AirtableScope.valid($0,"rec") })
            else { throw ComponentAdapterError.denied }
            let tests = ids.map { "RECORD_ID()='" + $0 + "'" }
            add("filterByFormula", tests.count == 1 ? tests[0] : "OR(" + tests.joined(separator:",") + ")")
        } else if !summary {
            if let key = input["sort"]?.text, !key.isEmpty {
                let direction = input["direction"]?.text ?? "asc"
                guard projection.contains(key), ["asc","desc"].contains(direction) else { throw ComponentAdapterError.denied }
                add("sort[0][field]", key)
                add("sort[0][direction]", direction)
            }
            if let expression = try grid.filter(input) { add("filterByFormula", expression) }
            if !cursor.isEmpty { add("offset", try Self.offset(.string(cursor))) }
        }
        let body = try await send(.get, [scope.base, scope.table], query)
        guard let rows = body["records"]?.arrayValue, rows.count <= count else { throw ComponentAdapterError.invalid }
        var seen = Set<String>()
        for row in rows {
            let id = try row.field("id")
            guard AirtableScope.valid(id, "rec"), seen.insert(id).inserted, ids.isEmpty || ids.contains(id),
                  let fields = row["fields"]?.objectValue, Set(fields.keys).isSubset(of:projection) else {
                throw ComponentAdapterError.denied
            }
        }
        let next = try Self.offset(body["offset"])
        guard next.isEmpty || (ids.isEmpty && next != cursor) else { throw ComponentAdapterError.invalid }
        return (rows, next)
    }

    static func offset(_ value: CJ?) throws -> String {
        guard let value else { return "" }
        guard let token = value.stringValue, (1...1024).contains(token.utf8.count),
              token.utf8.allSatisfy({ (33...126).contains($0) }), !token.contains("://") else {
            throw ComponentAdapterError.invalid
        }
        return token
    }
}

extension AirtableGrid {
    /// Airtable formulas require field names. Reject formula delimiters in
    /// metadata and never interpolate user-provided expression syntax.
    func filter(_ input: CJ) throws -> String? {
        let operation = input["predicate"]?.text ?? "all"
        if operation == "all" { return nil }
        let selected = try field(input.field("filter"))
        func reference(_ f: CJ) throws -> String {
            let name = try f.field("name")
            guard name.count <= 100, name.allSatisfy({ $0.isLetter || $0.isNumber || " -_".contains($0) })
            else { throw ComponentAdapterError.invalid }
            return "{" + name + "}"
        }
        let lhs = try reference(selected)
        if operation == "contains" {
            let term = try input.field("term")
            guard term.utf8.count <= 128, !term.contains(where:\.isNewline),
                  ["singleLineText","multilineText","singleSelect"].contains(selected["type"]?.text ?? "")
            else { throw ComponentAdapterError.invalid }
            let literal = term.replacingOccurrences(of:"\\",with:"\\\\").replacingOccurrences(of:"\"",with:"\\\"")
            return "SEARCH(\"" + literal + "\"," + lhs + ")>0"
        }
        let numeric = ["number","currency","percent"]
        guard numeric.contains(try selected.field("type")) else { throw ComponentAdapterError.denied }
        let rhs: String
        if operation == "belowField" {
            let other = try field(input.field("compare"))
            guard other["type"] == selected["type"] else { throw ComponentAdapterError.invalid }
            rhs = try reference(other)
        } else {
            guard operation == "below", case .number(let n) = try encode(input.field("term"), field:selected, clear:false)
            else { throw ComponentAdapterError.invalid }
            rhs = String(n)
        }
        return "AND(COUNT(" + lhs + "," + rhs + ")=2," + lhs + "<" + rhs + ")"
    }

    func version(_ row: CJ) throws -> String {
        try Self.digest(.array([.string(schema),row]))
    }

    func title(_ row: CJ) throws -> String {
        if let key = scope.fields.first, let field = try? field(key),
           field["type"] != .string("multipleRecordLinks"), let value = row["fields"]?[key],
           let text = scalar(value), !text.isEmpty { return String(text.prefix(96)) }
        return try row.field("id")
    }

    private func scalar(_ value: CJ) -> String? {
        switch value {
        case .string(let text): return text
        case .number(let n): return value.intValue.map(String.init) ?? String(n)
        case .bool(let checked): return String(checked)
        default: return nil
        }
    }

    func cells(_ row: CJ, linked: [String:String] = [:]) throws -> [CJ] {
        try scope.fields.map { id in
            func cell(_ label: String, _ state: String, _ value: String = "") -> CJ {
                .object(["id":.string(id),"label":.string(label),"state":.string(state),"value":.string(value)])
            }
            if hidden.contains(id) { return cell(id,"hidden") }
            let definition = try field(id)
            let label = try definition.field("name")
            guard let value = row["fields"]?[id] else { return cell(label,"omitted") }
            if value == .null || value == .array([]) || value == .string("") { return cell(label,"empty") }
            if definition["type"] == .string("multipleRecordLinks") {
                guard writable(definition), let entries = value.arrayValue, entries.count == linkedCount(entries, linked)
                else { return cell(label,"restricted") }
                return cell(label,"linked",entries.compactMap { entry in
                    linked[entry.text].map { $0 == entry.text ? $0 : ServiceRowText.qualified($0, by: entry.text) }
                }.joined(separator:"\n"))
            }
            if let text = scalar(value) { return cell(label,"returned",text) }
            if definition["type"] == .string("multipleSelects"), let entries = value.arrayValue,
               entries.allSatisfy({ $0.stringValue != nil }) {
                return cell(label,"returned",value.strings.joined(separator:"\n"))
            }
            return cell(label,"unsupported")
        }
    }

    private func linkedCount(_ values: [CJ], _ linked: [String:String]) -> Int {
        values.filter { linked[$0.text] != nil }.count
    }

    func preview(_ row: CJ) throws -> String {
        try cells(row).map { item in
            let text = item["value"]?.text ?? ""
            let value = text.isEmpty ? "⟨" + (item["state"]?.text ?? "") + "⟩" :
                String(text.prefix(80)) + (text.count > 80 ? "…" : "")
            return (item["label"]?.text ?? "") + " = " + value
        }.joined(separator:"\n")
    }

    func result(_ items: [CJ], next: String = "", version: String = "", status: String? = nil) throws -> CJ {
        let state = status ?? (next.isEmpty ? (items.isEmpty ? "empty" : "ok") : "partial")
        let output = CJ.object(["resource":.string(scope.resource),"source":.string(source),
            "asOf":.string(Date.now.ISO8601Format()),"next":.string(next),"schema":.string(schema),
            "version":.string(version),"status":.string(state),"items":.array(items)])
        guard try JSONEncoder().encode(output).count < 32_000 else { throw ComponentAdapterError.limit }
        return output
    }
}
