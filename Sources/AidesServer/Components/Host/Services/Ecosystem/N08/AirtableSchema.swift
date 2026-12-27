import AidesCore
import Foundation

struct AirtableScope: Sendable {
    let base: String
    let table: String
    let view: String
    let fields: [String]
    var resource: String { ([base, table, view] + fields).joined(separator: "/") }

    static func valid(_ id: String, _ kind: String) -> Bool {
        id.hasPrefix(kind) && id.wholeMatch(of: /[a-z]{3}[A-Za-z0-9]{14}/) != nil
    }

    init(_ target: String, input: CJ, writing: Bool = false) throws {
        let ids = target.components(separatedBy: "/")
        guard (4...11).contains(ids.count),
              Self.valid(ids[0], "app"), Self.valid(ids[1], "tbl"), Self.valid(ids[2], "viw"),
              ids.dropFirst(3).allSatisfy({ Self.valid($0, "fld") }),
              Set(ids).count == ids.count,
              input["resource"] == .string(target) || (!writing && input["resource"] == nil)
        else { throw ComponentAdapterError.denied }
        base = ids[0]
        table = ids[1]
        view = ids[2]
        fields = Array(ids.dropFirst(3))
    }
}

struct AirtableGrid: Sendable {
    let scope: AirtableScope
    let source: String
    let schema: String
    let visible: [CJ]
    let hidden: Set<String>

    static func digest(_ value: CJ) throws -> String {
        ComponentAdapterHost.digest(try JSONEncoder.sortedComponent(value))
    }

    init(scope: AirtableScope, generation: UUID, metadata: CJ) throws {
        func row(_ parent: CJ, _ key: String, _ id: String) throws -> CJ {
            let matches = parent[key]?.list.filter { $0["id"] == .string(id) } ?? []
            guard matches.count == 1, let match = matches.first else { throw ComponentAdapterError.denied }
            return match
        }
        let table = try row(metadata, "tables", scope.table)
        let view = try row(table, "views", scope.view)
        guard view["type"] == .string("grid"), let shown = view["visibleFieldIds"]?.arrayValue,
              shown.allSatisfy({ AirtableScope.valid($0.text, "fld") }) else { throw ComponentAdapterError.denied }
        self.scope = scope
        source = try [scope.base, table.field("name"), view.field("name")].joined(separator: " / ")
        hidden = Set(scope.fields).subtracting(shown.map(\.text))
        var selected = [CJ]()
        for id in scope.fields where shown.contains(.string(id)) {
            let field = try row(table, "fields", id)
            _ = try field.field("name")
            _ = try field.field("type")
            selected.append(field)
        }
        visible = selected
        schema = try Self.digest(.array([.id(generation), .string(scope.resource), .array(selected)]))
    }

    func field(_ id: String) throws -> CJ {
        guard let value = visible.first(where: { $0["id"] == .string(id) }) else {
            throw ComponentAdapterError.denied
        }
        return value
    }

    func writable(_ field: CJ) -> Bool {
        switch field["type"]?.text {
        case "singleLineText", "multilineText", "date", "dateTime", "number", "currency",
             "percent", "checkbox", "singleSelect", "multipleSelects": return true
        case "multipleRecordLinks":
            return field["options"]?["linkedTableId"] == .string(scope.table)
        default: return false
        }
    }

    func catalog() throws -> [CJ] {
        try scope.fields.map { id in
            if hidden.contains(id) {
                return .object(["id":.string(id), "choice":.string(id), "kind":.string("hidden"),
                                "values":.string(""), "editable":.bool(false)])
            }
            let item = try field(id)
            let options = item["options"]?["choices"]?.list.compactMap { $0["name"]?.stringValue } ?? []
            return .object(["id":.string(id), "choice":.string(ServiceRowText.qualified(try item.field("name"), by: id)),
                            "kind":.string(try item.field("type")), "editable":.bool(writable(item)),
                            "values":.string(options.joined(separator:"\n"))])
        }
    }

    func encode(_ text: String, field item: CJ, clear: Bool) throws -> CJ {
        let invalid = ComponentAdapterError.invalid
        guard writable(item) else { throw ComponentAdapterError.denied }
        let kind = try item.field("type")
        if clear {
            guard text.isEmpty else { throw invalid }
            if kind == "checkbox" { return .bool(false) }
            return ["multipleRecordLinks","multipleSelects"].contains(kind) ? .array([]) : .null
        }
        guard !text.isEmpty, text.utf8.count <= 4096 else { throw invalid }
        switch kind {
        case "singleLineText", "multilineText":
            guard kind == "multilineText" || !text.contains(where:\.isNewline) else { throw invalid }
            return .string(text)
        case "checkbox":
            guard let checked = Bool(text) else { throw invalid }
            return .bool(checked)
        case "date":
            let format = DateFormatter()
            format.locale = Locale(identifier:"en_US_POSIX")
            format.timeZone = TimeZone(secondsFromGMT:0)
            format.dateFormat = "yyyy-MM-dd"
            guard let date = format.date(from:text), format.string(from:date) == text else { throw invalid }
            return .string(text)
        case "dateTime":
            let iso = ISO8601DateFormatter()
            guard let time = iso.date(from:text), text == iso.string(from:time) else { throw invalid }
            return .string(text)
        case "number", "currency", "percent":
            guard text.wholeMatch(of: /-?[0-9]{1,15}(\.[0-9]{1,12})?/) != nil,
                  let value = Double(text), value.isFinite,
                  Decimal(string:text) == Decimal(string:String(value)) else { throw invalid }
            return .number(value)
        case "singleSelect","multipleSelects","multipleRecordLinks":
            let entries = text.components(separatedBy:"\n")
            guard Set(entries).count == entries.count, entries.count <= 20 else { throw invalid }
            if kind == "multipleRecordLinks" {
                guard entries.allSatisfy({ AirtableScope.valid($0, "rec") }) else { throw invalid }
            } else {
                let choices = item["options"]?["choices"]?.list ?? []
                guard entries.allSatisfy({ name in choices.filter { $0["name"] == .string(name) }.count == 1 })
                else { throw invalid }
                if kind == "singleSelect" {
                    guard entries.count == 1 else { throw invalid }
                    return .string(text)
                }
            }
            return .array(entries.map(CJ.string))
        default: throw ComponentAdapterError.denied
        }
    }
}
