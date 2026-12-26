import AidesCore
import Foundation

/// This is signed host configuration. None of the HTTP fields are read from
/// the connector. Native drivers pin the wire format in reviewed Swift code.
struct OAuthServiceAction: Equatable, Sendable {
    struct Page: Equatable, Sendable {
        let cursor, next, limit: String
        let maximum: Int
    }

    struct HTTP: Equatable, Sendable {
        let method, path: String
        let parameters: [String:String]
        let pagination: Page?
        let result: String?
        let fields: Set<String>
        let maxBytes: Int
    }

    let operation, action: String
    let scopes, callers, uses: Set<String>
    let http: HTTP?

    init(_ row: CJ, root: String, native: Bool) throws {
        let invalid = StorageError("Invalid OAuth operation.")
        func names(_ key: String) throws -> Set<String> {
            guard let list = row[key]?.arrayValue, (1...32).contains(list.count) else { throw invalid }
            let values = Set(list.compactMap(\.stringValue))
            guard values.count == list.count, values.allSatisfy({ $0.utf8.allSatisfy { $0 < 128 } })
            else { throw invalid }
            return values
        }
        guard row.objectValue?.count == (native ? 5 : 12),
              let operation = row["operation"]?.stringValue, PackageContract.validID(operation),
              let action = row["action"]?.stringValue else { throw invalid }
        self.operation = operation
        self.action = action
        scopes = try names("scopes")
        callers = try names("callers")
        uses = try names("uses")
        guard uses.isSubset(of:["display","localModel","cloudModel","storage","index","vector","automation"]),
              callers.isSubset(of:["agent","view","widget","automation"]),
              !callers.contains("widget") || action == "read",
              !callers.contains("automation") || (action == "refresh" && uses.contains("automation")),
              callers.isDisjoint(with:["view","widget"]) || uses.contains("display"),
              !callers.contains("agent") || !uses.isDisjoint(with:["localModel","cloudModel"])
        else { throw invalid }
        if native {
            guard ["read","create","update","send","delete","refresh"].contains(action) else { throw invalid }
            http = nil
            return
        }
        let methods = ["read":["GET"], "create":["POST"], "update":["PATCH","POST","PUT"], "delete":["DELETE"]]
        guard let method = row["method"]?.stringValue, methods[action]?.contains(method) == true,
              let path = row["path"]?.stringValue, path.hasPrefix(root + "/"), path.utf8.count <= 512,
              path.utf8.allSatisfy({ $0 < 128 }),
              let params = row["parameters"]?.objectValue, params.count <= 32,
              let maxBytes = row["maxBytes"]?.intValue, (1...1_048_576).contains(maxBytes),
              let result = row["result"], let page = row["pagination"] else { throw invalid }
        let fields = try names("fields")
        guard fields.allSatisfy(OAuthServiceProfile.validField),
              result == .null || (action == "read" && result.stringValue.map(OAuthServiceProfile.validField) == true)
        else { throw invalid }
        let parameters = params.compactMapValues(\.stringValue)
        guard parameters.count == params.count, parameters.allSatisfy({ key, location in
            Self.validParameter(key) && (["path","query"].contains(location)
                || (location == "body" && ["create","update"].contains(action)))
        }) else { throw invalid }
        var placeholders = Set<String>()
        for part in path.dropFirst(root.count + 1).split(separator:"/",omittingEmptySubsequences:false) {
            if part.hasPrefix("{") && part.hasSuffix("}") {
                let key = String(part.dropFirst().dropLast())
                guard parameters[key] == "path", placeholders.insert(key).inserted else { throw invalid }
            } else if part.wholeMatch(of:/[A-Za-z0-9_-][A-Za-z0-9._~-]{0,127}/) == nil { throw invalid }
        }
        guard Set(parameters.filter { $0.value == "path" }.keys) == placeholders else { throw invalid }
        let pagination: Page?
        if page == .null {
            pagination = nil
        } else {
            guard page.objectValue?.count == 4, let result = result.stringValue,
                  let cursor = page["cursor"]?.stringValue, let next = page["next"]?.stringValue,
                  let limit = page["limit"]?.stringValue, limit != cursor, next != result,
                  parameters[cursor] == "query", parameters[limit] == "query",
                  OAuthServiceProfile.validField(next),
                  let maximum = page["maximum"]?.intValue, (1...200).contains(maximum)
            else { throw invalid }
            pagination = Page(cursor:cursor,next:next,limit:limit,maximum:maximum)
        }
        http = HTTP(method:method,path:path,parameters:parameters,pagination:pagination,
                    result:result.stringValue,fields:fields,maxBytes:maxBytes)
    }

    static func validParameter(_ name: String) -> Bool {
        let key = name.lowercased().replacingOccurrences(of:"_",with:"")
        return OAuthServiceProfile.validField(name) &&
            !["resource","url","uri","host","endpoint","origin","path","method","headers",
              "clientid","redirecturi","scope","scopes","callback","granttype","bearer"].contains(key)
    }
}

extension OAuthServiceProfile {
    static func requiresNative(_ id: String) -> Bool {
        ["todoist","linear","airtable","dropbox","zoom","trakt"].contains(id)
    }

    func permits(_ selected: Set<String>) -> Bool {
        guard !selected.isEmpty, selected.isSubset(of:scopes.keys) else { return false }
        if actions.isEmpty { return true }
        // Avoid requesting orphan permissions that cannot be used by any
        // operation under this selection (e.g. write without its read scope).
        let usable = actions.filter { $0.scopes.isSubset(of:selected) }
        return Set(usable.flatMap(\.scopes)) == selected
    }

    func permits(_ selected: Set<String>, for op: CJ) -> Bool {
        guard permits(selected), matches(operation:op) else { return false }
        return actions.isEmpty || action(for:op)?.scopes.isSubset(of:selected) == true
    }

    func action(for op: CJ) -> OAuthServiceAction? {
        guard op["execution"]?["profile"]?["id"] == .string(profileID),
              let row = actions.first(where:{ op["id"] == .string($0.operation) }),
              op["connection"] == .string(entry), op["execution"]?["action"] == .string(row.action),
              let availability = op["availability"]?.strings, !availability.isEmpty,
              row.callers.isSuperset(of:availability) else { return nil }
        if native {
            let routes = ServiceHost.adapters.flatMap { $0.routes }.filter {
                $0.profile == id && $0.operation == row.operation
            }
            guard routes.count == 1, let route = routes.first, route.origin == origin,
                  route.methods.contains("oauth"), route.action == row.action,
                  route.scopes == row.scopes, route.callers.isSuperset(of:row.callers),
                  op["execution"]?["capability"] == .string(row.action == "refresh" ? "sync" : "service"),
                  availability.allSatisfy({ HostContract.permits(op,$0) }) else { return nil }
            return row
        }
        guard let plan = row.http, (try? Self.validateReference(op)) != nil,
              let input = op["input"]?["properties"]?.objectValue,
              Set(input.keys) == Set(plan.parameters.keys),
              let required = op["input"]?["required"]?.strings,
              plan.parameters.allSatisfy({ key, location in
                  location != "path" || (required.contains(key) && input[key]?["type"] == .string("string"))
              }),
              let output = op["output"]?["properties"]?.objectValue else { return nil }
        if let result = plan.result {
            guard output[result]?["type"] == .string("array"),
                  let fields = output[result]?["items"]?["properties"]?.objectValue,
                  Set(fields.keys) == plan.fields, op["output"]?["required"]?.strings == [result]
            else { return nil }
            if let page = plan.pagination {
                guard input[page.cursor]?["type"] == .string("string"),
                      !required.contains(page.cursor),
                      input[page.limit]?["type"] == .string("integer"),
                      output[page.next]?["type"] == .string("string"), output.count == 2 else { return nil }
            } else if output.count != 1 { return nil }
        } else if Set(output.keys) != plan.fields || output.values.contains(where:{ $0["type"] == .string("array") }) {
            return nil
        }
        return row
    }
}
