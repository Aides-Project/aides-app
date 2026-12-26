import AidesCore
import Foundation

/// One native transition. Only the named input keys are resolved by the
/// gateway. The pinned column and nonce stay in the transient submitted row.
struct LarkRequest: Equatable {
    let operation: String
    let input: ComponentJSON
    let column: ComponentJSON?
    let schema: ComponentJSON?

    func prepare(_ action: ComponentJSON, fields: ComponentJSON) -> (action: ComponentJSON, row: ComponentJSON)? {
        guard operation == action.fieldID, let keys = LarkNativeAccess.inputs[operation],
              Set(input.objectValue?.keys.map { $0 } ?? []) == keys,
              let selected = ProjectNativeAction.selected(action,row:input,fields:fields) else { return nil }
        let row = input.updating("_column",column).updating("_schema",schema)
            .updating("_selection",.string(UUID().uuidString))
        return (selected,row)
    }
}

/// Built only from the last explicit native response on this lease. Every
/// field or filter change consumes the response through ComponentActionForm.
struct LarkSelection {
    let operation: String
    let input: ComponentJSON
    let result: ComponentJSON
    let rows: [ComponentJSON]
    let column: LarkNativeColumn?
    let page: Int
    let ready: Bool
    let verified: Bool

    static func validID(_ id: String) -> Bool { id.wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil }
    static func digest(_ value: String) -> Bool { value.wholeMatch(of: /[a-f0-9]{64}/) != nil }

    init?(_ form: ComponentActionForm, source: String) {
        guard let operation = form.actionID, LarkNativeAccess.inputs[operation] != nil,
              let submitted = form.submittedRow, form.submittedFields == form.fields,
              let result = form.result, result.text("source") == source,
              LarkNativeAccess.accepts(result.text("resource"),source:source),
              result["resource"] == form.fields["resource"], let rows = result["items"]?.arrayValue,
              Set(rows.map(\.fieldID)).count == rows.count, rows.allSatisfy({ Self.validID($0.fieldID) }),
              ["ok","empty","partial","offline","rateLimited"].contains(result.text("status")) else { return nil }
        let request = submitted == .null ? form.fields : submitted
        guard request["resource"] == result["resource"],
              submitted == .null ? operation == "search" : UUID(uuidString:submitted.text("_selection")) != nil,
              operation == "search" || Self.validID(request.text("file")) else { return nil }
        self.operation = operation
        input = request
        self.result = result
        self.rows = rows
        page = Int(request.text("page")) ?? 1
        column = request["_column"].flatMap(LarkNativeColumn.init)
        ready = ["ok","empty","partial"].contains(result.text("status")) &&
            !LarkNativeAccess.writes.contains(operation)
        verified = Self.matchesReceipt(operation,request:request,result:result)
    }

    static func matchesReceipt(_ operation: String, request: ComponentJSON, result: ComponentJSON) -> Bool {
        guard LarkNativeAccess.writes.contains(operation), result.flag("verified"), result.text("status") == "ok",
              result.items("items").count == 1, let item = result.items("items").first,
              item.fieldID == result.fieldID, validID(item.fieldID) else { return false }
        if operation == "append" {
            guard let previous = Int(request.text("revision")), let current = Int(result.text("revision")),
                  current > previous, digest(result.text("version")), item.text("type") == "paragraph" else { return false }
            return item.text("title").utf8.elementsEqual(request.text("text").utf8)
        }
        guard let column = request["_column"].flatMap(LarkNativeColumn.init),
              let display = column.display(request.text("value")),
              item.fieldID.hasPrefix("rec"), item.text("value").utf8.elementsEqual(display.utf8),
              item["before"] == (request["before"] ?? .string("")) else { return false }
        return operation == "create" || item["id"] == request["record"]
    }

    private func request(_ id: String, _ values: [String:ComponentJSON] = [:],
                         selected: ComponentJSON? = nil) -> LarkRequest? {
        guard ready, id != "records" || operation != "records" || currentSchema, let keys = LarkNativeAccess.inputs[id] else { return nil }
        var fields = [String:ComponentJSON]()
        for key in keys {
            guard let value = values[key] ?? input[key], value.stringValue != nil else { return nil }
            fields[key] = value
        }
        let pin = ["records","create","update"].contains(id)
        return LarkRequest(operation:id,input:.object(fields),column:pin ? selected ?? column?.row : nil,
                           schema:pin ? result["schema"] : nil)
    }

    func turn(to number: Int) -> LarkRequest? {
        guard (1...20).contains(number), number == page - 1 || (number == page + 1 && result.text("next") == String(number)),
              operation != "blocks" || input.text("block").isEmpty else { return nil }
        return request(operation,["page":.string(String(number))])
    }

    func open(_ row: ComponentJSON) -> LarkRequest? {
        guard rows.contains(row) else { return nil }
        let first = ComponentJSON.string("1")
        switch operation {
        case "search":
            if row.text("type") == "docx" { return request("blocks",["page":first,"file":.string(row.fieldID),"block":.string("")]) }
            guard row.text("type") == "bitable" else { return nil }
            return request("tables",["page":first,"file":.string(row.fieldID)])
        case "tables" where row.fieldID.hasPrefix("tbl"):
            return request("views",["page":first,"table":.string(row.fieldID)])
        case "views" where row.fieldID.hasPrefix("vew"):
            return request("fields",["page":first,"view":.string(row.fieldID)])
        case "fields":
            guard Self.digest(result.text("schema")), LarkNativeColumn(row) != nil else { return nil }
            return request("records",["page":first,"field":.string(row.fieldID),"query":.string("")],selected:row)
        default: return nil
        }
    }

    var appliedFilter: String {
        switch operation {
        case "blocks": input.text("block")
        case "records": input.text("query")
        default: ""
        }
    }

    func filter(_ value: String) -> LarkRequest? {
        switch operation {
        case "blocks" where value.isEmpty || Self.validID(value):
            request("blocks",["page":.string("1"),"block":.string(value)])
        case "records" where value.utf8.count <= 512 && currentSchema:
            request("records",["page":.string("1"),"query":.string(value)])
        default: nil
        }
    }

    func reloadFields() -> LarkRequest? {
        guard operation == "records" else { return nil }
        return request("fields",["page":.string("1")])
    }

    var currentSchema: Bool {
        guard operation == "records", let column else { return false }
        return Self.digest(result.text("schema")) && input["_schema"] == result["schema"] &&
            result["field"] == input["field"] && result["field"] == column.row["id"] &&
            result.text("fieldName").utf8.elementsEqual(column.row.text("title").utf8)
    }

    func append(_ text: String) -> LarkRequest? {
        guard operation == "blocks", Self.digest(result.text("version")),
              let revision = Int(result.text("revision")), revision > 0, let document = result["document"],
              !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, text.utf8.count <= 4000,
              text.rangeOfCharacter(from:CharacterSet.controlCharacters.union(.newlines)) == nil else { return nil }
        return request("append",["text":.string(text),"document":document,"revision":.string(String(revision)),
                                  "version":.string(result.text("version"))])
    }

    func editable(_ row: ComponentJSON) -> Bool {
        currentSchema && column?.editable == true && rows.contains(row) && row.flag("editable") &&
            row.fieldID.hasPrefix("rec") && Self.digest(row.text("version")) &&
            !row.text("before").isEmpty && row["before"] == row["value"]
    }

    /// An empty selection is never interpreted as an insert. The user must
    /// explicitly choose Create separately from every selected row.
    func change(_ row: ComponentJSON?, creating: Bool, value: String) -> LarkRequest? {
        guard currentSchema, let column, let display = column.display(value) else { return nil }
        var values: [String:ComponentJSON] = [
            "fieldName":.string(column.row.text("title")), "schema":.string(result.text("schema")), "value":.string(value)
        ]
        if creating { return row == nil ? request("create",values) : nil }
        guard let row, editable(row), row.text("before") != display else { return nil }
        values["record"] = row["id"]
        values["version"] = row["version"]
        values["before"] = row["before"]
        return request("update",values)
    }
}
