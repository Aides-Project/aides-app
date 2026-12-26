import AidesCore
import Foundation

enum LarkTables {
    static func routes(_ region: LarkRegion) -> [ServiceRoute] {
        func route(_ operation: String, _ fields: Set<String>, _ scope: Set<String>,
                   action: String = "read") -> ServiceRoute {
            ServiceRoute(profile:region.rawValue, operation:operation, action:action,
                         origin:region.origin, endpoint:.official(region.origin), methods:["oauth"],
                         scopes:scope.union(["folder.read","base.read"]),
                         callers:operation == "records" ? ["view","widget"] : ["view"],
                         inputs:fields.union(["resource","file"]), uses:[.display])
        }
        let writing: Set<String> = ["table","view","field","fieldName","schema","value"]
        return [
            route("tables",["page"],[]),
            route("views",["table","page"],[]),
            route("fields",["table","view","page"],[]),
            route("records",["table","view","field","query","page"],[]),
            route("create",writing,["base.create"],action:"create"),
            route("update",writing.union(["record","version","before"]),["base.update"],action:"update")
        ]
    }

    static func run(_ api: LarkAPI, _ file: LarkFile) async throws -> CJ {
        guard let route = routes(api.region).first(where: { $0.operation == api.operation }),
              let fields = api.input.objectValue, route.inputs.isSuperset(of:fields.keys),
              route.callers.contains(api.caller), file.type == "bitable", api.input["file"] == .string(file.id)
        else { throw ComponentAdapterError.denied }
        let base = LarkBase(api:api,file:file)
        if route.action != "read" {
            // LarkGate holds the cross-device writer lease for this file.
            return try await base.grid(base.selectedTable()).change()
        }
        let result: CJ
        switch api.operation {
        case "tables","views":
            let views = api.operation == "views"
            if views { _ = try await base.selectedTable() }
            let listing = try await base.catalog(views:views)
            result = api.result(listing.rows,next:listing.next)
        case "fields","records":
            let grid = try await base.grid(base.selectedTable())
            result = try await api.operation == "fields" ? grid.fields() : grid.list()
        default: throw ComponentAdapterError.denied
        }
        guard try await api.selectedFile("bitable") == file else { throw ComponentAdapterError.denied }
        return result
    }
}

extension LarkGrid {
    func change() async throws -> CJ {
        let create = api.operation == "create"
        guard api.caller == "view", create || api.operation == "update",
              api.input["schema"] == .string(schema) else { throw ComponentAdapterError.conflict }
        let cell = try selectedCell()
        guard let name = api.input["fieldName"]?.stringValue,
              name.utf8.elementsEqual(cell.column.name.utf8),
              let value = api.input["value"]?.stringValue else { throw ComponentAdapterError.conflict }
        let encoded = try cell.encode(value)
        let id = try create ? nil : base.identifier("record","rec")
        var query: [URLQueryItem] = [.init(name:"user_id_type",value:"open_id")]
        if let id {
            // Recheck membership using the provider's view. Using a GET by
            // record ID here could bypass a filter or a removed row.
            guard let row = try await records(cell,selected:id).rows.first,
                  row["editable"] == .bool(true), api.input["version"] == row["version"],
                  api.input["before"] == row["before"], row["before"] != cell.plain(encoded).map(CJ.string)
            else { throw ComponentAdapterError.conflict }
            // Paging through a view may take several requests. Resolve names
            // again after that scan. The remote PUT has no atomic condition.
            guard try await base.grid(base.selectedTable()).schema == schema else {
                throw ComponentAdapterError.conflict
            }
        } else {
            query.append(.init(name:"client_token",value:api.requestID.uuidString.lowercased()))
        }
        guard try await api.selectedFile("bitable") == base.file else { throw ComponentAdapterError.denied }
        let body = CJ.object(["fields":.object([name:encoded])])
        let path = root + (id.map { [$0] } ?? [])
        let ack = try await api.request(create ? .post(body) : .replace(body),path,query)
        guard let receipt = ack["record"]?["record_id"]?.stringValue, receipt.hasPrefix("rec"),
              LarkAPI.valid(receipt), id == nil || receipt == id,
              try await api.selectedFile("bitable") == base.file else { throw ComponentAdapterError.unknown }
        let fresh = try await base.grid(base.selectedTable())
        guard fresh.schema == schema else { throw ComponentAdapterError.unknown }
        // A change can remove this row from the follow-up view. Read only
        // the acknowledged ID for verification and never project other data.
        let verified = try await api.request(.get,root + [receipt],
            [.init(name:"user_id_type",value:"open_id"),.init(name:"text_field_as_array",value:"true")])
        guard let record = verified["record"], record["record_id"] == .string(receipt),
              cell.matches(record["fields"]?[name],encoded), let actual = cell.plain(encoded)
        else { throw ComponentAdapterError.unknown }
        let item: CJ = .object(["id":.string(receipt),"title":.string(String(actual.prefix(256))),
                                "value":.string(actual),"before":api.input["before"] ?? .string(""),
                                "link":.string(link(receipt))])
        return api.result([item],extra:["verified":.bool(true),"id":.string(receipt)])
    }
}
