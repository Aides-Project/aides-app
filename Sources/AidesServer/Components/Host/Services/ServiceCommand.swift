import AidesCore
import Foundation

struct ServicePlan {
    let method: String
    let headers: [String: String]
    let body: Data?
    let mutating: Bool
}

/// Constructed by the trusted adapter after checking the selected resource,
/// tenant, version and provider-specific arguments. No Codable escape hatch.
enum ServiceCommand: Sendable {
    case get, head, options, propfind(depth: Int)
    case notionQuery(CJ), graphql(StaticString, variables: CJ)
    case post(CJ), patch(CJ), put(Data), delete, mkcol
    case move(to: [String]), copy(to: [String])

    func prepare(on endpoint: ServiceEndpoint, path: [String], action: String,
                 headers: [String: String]) throws -> ServicePlan {
        let denied = ComponentAdapterError.denied
        var allowed: Set<String> = ["accept", "if-match", "if-none-match", "if-modified-since",
                                    "prefer", "consistencylevel", "notion-version"]
        switch self {
        case .get:
            allowed.formUnion(["range", "if-range"])
            if ["data.sec.gov", "www.sec.gov"].contains(endpoint.authority) { allowed.insert("user-agent") }
        case .post, .patch: allowed.insert("idempotency-key")
        case .put: allowed.insert("content-type")
        default: break
        }
        var fields = [String: String]()
        for (name, value) in headers {
            let key = name.lowercased()
            guard allowed.contains(key), fields[key] == nil, !value.isEmpty,
                  value.utf8.allSatisfy({ (32...126).contains($0) }) else { throw denied }
            fields[key] = value
        }
        if let tag = fields["if-match"] {
            guard tag.wholeMatch(of: /"[^" ]*"/) != nil, fields["if-none-match"] == nil else { throw denied }
        }
        func plan(_ method: String, body: Data? = nil, writes: [String] = []) throws -> ServicePlan {
            guard writes.isEmpty || writes.contains(action) else { throw denied }
            if !writes.isEmpty {
                guard fields["if-modified-since"] == nil,
                      fields["if-none-match"] == nil || (action == "create" && fields["if-none-match"] == "*")
                else { throw denied }
            }
            return ServicePlan(method: method, headers: fields, body: body, mutating: !writes.isEmpty)
        }
        func json(_ value: CJ) throws -> Data {
            guard value.objectValue != nil else { throw ComponentAdapterError.invalid }
            fields["content-type"] = "application/json"
            return try JSONEncoder().encode(value)
        }
        switch self {
        case .get: return try plan("GET")
        case .head: return try plan("HEAD")
        case .options: return try plan("OPTIONS")
        case .propfind(let depth):
            guard depth == 0 || depth == 1 else { throw denied }
            fields["depth"] = String(depth)
            fields["content-type"] = "application/xml; charset=utf-8"
            let properties = """
            <d:propfind xmlns:d="DAV:"><d:prop><d:displayname/><d:resourcetype/>
            <d:getcontentlength/><d:getcontenttype/><d:getlastmodified/><d:getetag/></d:prop></d:propfind>
            """
            return try plan("PROPFIND", body: Data(properties.utf8))
        case .notionQuery(let value):
            guard endpoint.authority == "api.notion.com", try endpoint.url().path == "/v1",
                  path == ["search"] || (path.count == 3 && path.first == "data_sources" && path.last == "query")
            else { throw denied }
            return try plan("POST", body: json(value))
        case .graphql(let literal, let variables):
            // No operation names, fragments, strings or syntax from runtime
            // input. Bind all caller data through the variables object only.
            let query = literal.description.trimmingCharacters(in: .whitespacesAndNewlines)
            guard path.last == "graphql", variables.objectValue != nil,
                  query.firstMatch(of: /^query\b/) != nil, query.last == "}",
                  query.firstMatch(of: /\b(mutation|subscription|fragment)\b/) == nil,
                  !query.contains("#"), !query.contains("\"") else { throw denied }
            var depth = 0
            for index in query.indices {
                if query[index] == "{" { depth += 1 }
                if query[index] == "}" {
                    depth -= 1
                    guard depth > 0 || (depth == 0 && index == query.indices.last) else { throw denied }
                }
            }
            guard depth == 0 else { throw denied }
            return try plan("POST", body: json(.object(["query": .string(query), "variables": variables])))
        case .post(let value):
            return try plan("POST", body: json(value), writes: ["create", "send", "update"])
        case .patch(let value):
            return try plan("PATCH", body: json(value), writes: ["update"])
        case .put(let bytes):
            if action == "create" {
                guard fields["if-match"] == nil else { throw denied }
                fields["if-none-match"] = "*"
            } else if fields["if-match"] == nil { throw denied }
            return try plan("PUT", body: bytes, writes: ["create", "update"])
        case .delete: return try plan("DELETE", writes: ["delete"])
        case .mkcol: return try plan("MKCOL", writes: ["create"])
        case .move(let to), .copy(let to):
            guard !to.isEmpty, !path.isEmpty, to != path else { throw denied }
            fields["destination"] = try endpoint.url(segments: to).absoluteString
            fields["overwrite"] = "F"
            if case .move = self { return try plan("MOVE", writes: ["update"]) }
            return try plan("COPY", writes: ["create"])
        }
    }
}
