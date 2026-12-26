import AidesCore
import Foundation

struct LarkBase: Sendable {
    let api: LarkAPI
    let file: LarkFile

    var tables: [String] { ["bitable", "v1", "apps", file.id, "tables"] }

    static func digest(_ value: CJ) throws -> String {
        ComponentAdapterHost.digest(try JSONEncoder.sortedComponent(value))
    }

    func identifier(_ key: String, _ prefix: String) throws -> String {
        guard let id = api.input[key]?.stringValue, id.hasPrefix(prefix), LarkAPI.valid(id)
        else { throw ComponentAdapterError.invalid }
        return id
    }

    /// A selected table must be present in this Base. Never accept a caller's
    /// link, field name, continuation URL or executable filter.
    func catalog(views: Bool, selected: String? = nil) async throws -> (rows:[CJ], next:Int?) {
        let page = try selected == nil ? api.page() : 1
        var path = tables
        if views { path += [try identifier("table","tbl"), "views"] }
        var output = [CJ](), ids = Set<String>(), next: Int?
        try await api.listing(path, parameters:[], key:"items", tokenKey:"page_token", count:50) { rows,index,more in
            for row in rows {
                let id = try row.field(views ? "view_id" : "table_id")
                let name = try row.field(views ? "view_name" : "name")
                guard LarkAPI.valid(id), id.hasPrefix(views ? "vew" : "tbl"), ids.insert(id).inserted,
                      name.utf8.count <= 1024, LarkCell.safe(name) else { throw ComponentAdapterError.invalid }
                guard selected.map({ $0 == id }) ?? (index == page) else { continue }
                var entry: [String:CJ] = ["id":.string(id),"title":.string(name)]
                if views {
                    let type = try row.field("view_type")
                    guard LarkAPI.valid(type) else { throw ComponentAdapterError.invalid }
                    entry["type"] = .string(type)
                }
                output.append(.object(entry))
            }
            if selected != nil { return !output.isEmpty }
            if index == page && more { next = index + 1 }
            return index == page
        }
        return (output,next)
    }

    func selectedTable() async throws -> CJ {
        let id = try identifier("table","tbl")
        guard let table = try await catalog(views:false,selected:id).rows.first
        else { throw ComponentAdapterError.denied }
        return table
    }

    func grid(_ table: CJ) async throws -> LarkGrid {
        let id = try identifier("table","tbl"), viewID = try identifier("view","vew")
        let root = tables + [id]
        let detail = try await api.request(.get, root + ["views",viewID])
        guard let view = detail["view"], view["view_id"] == .string(viewID),
              let visibility = view["property"]?["hidden_fields"],
              let name = view["view_name"]?.stringValue, !name.isEmpty, name.utf8.count <= 1024, LarkCell.safe(name),
              let type = view["view_type"]?.stringValue, LarkAPI.valid(type)
        else { throw ComponentAdapterError.denied }
        // Both regional view-detail APIs show explicit null for an empty
        // hidden list. An omitted key does not establish field visibility.
        let hidden: CJ = visibility == .null ? .array([]) : visibility
        guard let rawIDs = hidden.arrayValue, rawIDs.count == Set(hidden.strings).count,
              hidden.strings.allSatisfy({ LarkAPI.valid($0) }) else { throw ComponentAdapterError.denied }
        let suppressed = Set(hidden.strings)
        var columns = [LarkColumn](), metadata = [CJ](), ids = Set<String>(), names = Set<String>()
        try await api.listing(root + ["fields"], parameters:[], key:"items", tokenKey:"page_token", count:100) { rows,_,_ in
            for raw in rows {
                let field = try LarkColumn(raw)
                // Native choices use one ID=label per line. LarkColumn has
                // already restricted IDs to ASCII identifiers. Unlike cell
                // text, a label must never start a second option.
                guard ids.insert(field.id).inserted, names.insert(field.name).inserted,
                      LarkCell.safe(field.name), field.options.values.allSatisfy({
                          LarkCell.safe($0) && $0.rangeOfCharacter(from:.newlines) == nil
                      })
                else { throw ComponentAdapterError.invalid }
                guard !suppressed.contains(field.id) else { continue }
                guard columns.count < 500 else { throw ComponentAdapterError.limit }
                columns.append(field)
                metadata.append(raw)
            }
            return false
        }
        let schema = try Self.digest(.array([.string(api.binding),.string(api.resource),.string(api.openID),
                                             file.item,table,view,.array(metadata)]))
        return try LarkGrid(base:self, table:id, tableName:table.field("title"), view:viewID,
                            viewName:name, columns:columns, schema:schema)
    }
}

struct LarkGrid: Sendable {
    let base: LarkBase
    let table: String
    let tableName: String
    let view: String
    let viewName: String
    let columns: [LarkColumn]
    let schema: String
    var api: LarkAPI { base.api }
    var root: [String] { base.tables + [table, "records"] }
    var extra: [String:CJ] {
        ["schema":.string(schema),"tableName":.string(tableName),"viewName":.string(viewName)]
    }

    func fields() throws -> CJ {
        let page = try api.page()
        let rows = try columns.dropFirst((page-1)*25).prefix(25).map { column -> CJ in
            let options = column.options.sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value }.joined(separator:"\n")
            guard options.utf8.count <= 8192 else { throw ComponentAdapterError.limit }
            return .object(["id":.string(column.id),"title":.string(column.name),"type":.string(String(column.type)),
                            "editable":.bool(LarkCell(column:column,selfID:api.openID).editable),
                            "options":.string(options)])
        }
        return api.result(rows,next:columns.count > page * 25 ? page + 1 : nil,extra:extra)
    }

    func selectedCell() throws -> LarkCell {
        let id = api.input["field"]?.stringValue ?? ""
        let field = id.isEmpty && api.operation == "records"
            ? columns.first(where:{ $0.type == 1 }) ?? columns.first : columns.first(where:{ $0.id == id })
        guard let field else { throw ComponentAdapterError.denied }
        return LarkCell(column:field,selfID:api.openID)
    }

    func link(_ id: String) -> String {
        base.file.link + "?table=" + table + "&view=" + view + "&record=" + id
    }

    func records(_ cell: LarkCell, selected: String? = nil) async throws -> (rows:[CJ],next:Int?) {
        let page = try selected == nil ? api.page() : 1
        let term = api.input["query"]?.stringValue ?? ""
        guard term.utf8.count <= 512 else { throw ComponentAdapterError.invalid }
        let label = columns.first { $0.type == 1 }
        let names = Set([cell.column.name,label?.name].compactMap { $0 }).sorted()
        let encoded = String(decoding:try JSONEncoder().encode(names),as:UTF8.self)
        let params: [URLQueryItem] = [
            .init(name:"view_id",value:view),.init(name:"field_names",value:encoded),
            .init(name:"text_field_as_array",value:"true"),.init(name:"user_id_type",value:"open_id"),
            .init(name:"automatic_fields",value:"true")
        ]
        var output = [CJ](), ids = Set<String>(), next: Int?
        let widget = api.caller == "widget"
        try await api.listing(root,parameters:params,key:"items",tokenKey:"page_token",count:widget ? 6 : 20) { rows,index,more in
            for row in rows {
                let id = try row.field("record_id")
                guard id.hasPrefix("rec"), LarkAPI.valid(id), ids.insert(id).inserted,
                      let fields = row["fields"]?.objectValue else { throw ComponentAdapterError.invalid }
                guard selected.map({ $0 == id }) ?? (index == page) else { continue }
                let value = cell.plain(fields[cell.column.name])
                let labelText = label.flatMap { LarkCell(column:$0,selfID:api.openID).plain(fields[$0.name]) }
                let title = String((labelText ?? id).prefix(256))
                guard term.isEmpty || title.localizedCaseInsensitiveContains(term)
                        || value?.localizedCaseInsensitiveContains(term) == true else { continue }
                var item: [String:CJ] = ["id":.string(id),"title":.string(title),"link":.string(link(id))]
                if !widget {
                    item["editable"] = .bool(cell.editable && value != nil)
                    item["version"] = .string(try LarkBase.digest(.array([.string(schema),.string(cell.column.id),row])))
                    if let value { item["value"] = .string(value); item["before"] = .string(value) }
                }
                output.append(.object(item))
            }
            if selected != nil { return !output.isEmpty }
            if page == index && more { next = index + 1 }
            return page == index
        }
        return (output,next)
    }

    func list() async throws -> CJ {
        let cell = try selectedCell()
        let listing = try await records(cell)
        var info = extra
        if api.caller == "widget" { info.removeValue(forKey:"schema") }
        else {
            info["field"] = .string(cell.column.id)
            info["fieldName"] = .string(cell.column.name)
        }
        return api.result(listing.rows,next:listing.next,extra:info)
    }
}
