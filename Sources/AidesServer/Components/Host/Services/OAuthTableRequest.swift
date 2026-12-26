import AidesCore
import Foundation
import Synchronization

/// A single page or mutation. The package supplies scalar data, never a URL,
/// headers, a method, or an instruction to follow provider-supplied links.
struct OAuthTableRequest: Sendable {
    let endpoint: ServiceEndpoint
    let url: URL
    let body: Data?
    let plan: OAuthServiceAction.HTTP
    let output: CJ
    private let rowLimit: Int
    private let cursor: String?

    init(profile: OAuthServiceProfile, operation: CJ, input: CJ) throws {
        guard profile.isActive, !profile.native, let plan = profile.action(for:operation)?.http,
              let schema = operation["input"], let output = operation["output"],
              let values = input.objectValue, values.keys.allSatisfy(OAuthServiceAction.validParameter)
        else { throw ComponentAdapterError.denied }
        try ComponentSchema.check(input,schema)
        self.output = output
        self.plan = plan
        endpoint = try ServiceEndpoint(official:profile.origin + profile.apiRoot)
        let segments = try plan.path.dropFirst(profile.apiRoot.count + 1).split(separator:"/").map { part in
            guard part.hasPrefix("{") else { return String(part) }
            let key = String(part.dropFirst().dropLast())
            guard let text = values[key]?.stringValue,
                  text.wholeMatch(of:/[A-Za-z0-9_-][A-Za-z0-9._~-]{0,127}/) != nil
            else { throw ComponentAdapterError.invalid }
            return text
        }
        let address = try endpoint.url(segments:segments).absoluteString
        guard address != profile.revocationURL,
              ![profile.authorizationURL,profile.tokenURL,profile.origin + profile.identityPath].contains(address)
        else { throw ComponentAdapterError.denied }

        var query = [URLQueryItem]()
        var data = [String:CJ]()
        var inputs = values
        if let page = plan.pagination {
            let declared = schema["properties"]?[page.limit]?["maximum"]?.intValue ?? page.maximum
            let maximum = inputs[page.limit]?.intValue ?? min(page.maximum,declared)
            guard (1...page.maximum).contains(maximum) else { throw ComponentAdapterError.limit }
            inputs[page.limit] = .int(maximum)
            try ComponentSchema.check(.object(inputs),schema)
            rowLimit = maximum
            if let token = inputs[page.cursor] { cursor = try Self.opaque(token) }
            else { cursor = nil }
        } else {
            rowLimit = 200
            cursor = nil
        }
        for key in inputs.keys.sorted() {
            guard let value = inputs[key] else { throw ComponentAdapterError.invalid }
            if let text = value.stringValue {
                guard text.utf8.count <= 32 << 10, ComponentContentText.safe(text)
                else { throw ComponentAdapterError.invalid }
            }
            switch plan.parameters[key] {
            case "path": continue
            case "query":
                let scalar = try value.stringValue ?? String(decoding:JSONEncoder().encode(value),as:UTF8.self)
                guard scalar.utf8.count <= 4096, ComponentContentText.safe(scalar,multiline:false)
                else { throw ComponentAdapterError.invalid }
                query.append(URLQueryItem(name:key,value:scalar))
            case "body": data[key] = value
            default: throw ComponentAdapterError.denied
            }
        }
        url = try endpoint.url(segments:segments,query:query)
        if ["POST","PATCH","PUT"].contains(plan.method) {
            let encoded = try JSONEncoder().encode(CJ.object(data))
            guard encoded.count <= 128 << 10 else { throw ComponentAdapterError.limit }
            body = encoded
        } else { body = nil }
    }

    private static func opaque(_ value: CJ) throws -> String {
        guard let token = value.stringValue,
              token.wholeMatch(of:#/[A-Za-z0-9._~+/=-]{1,4096}/#) != nil else { throw ComponentAdapterError.invalid }
        return token
    }

    /// The lease is checked after TLS negotiation and again before delivery.
    /// An inconclusive response after dispatch must never trigger a write retry.
    func perform(transport: ServiceTransport, secret: HostAccountSecret,
                 recheck: @escaping @Sendable () async throws -> Void) async throws -> CJ {
        var headers = ["Accept":"application/json","Authorization":"Bearer " + secret.access]
        if body != nil { headers["Content-Type"] = "application/json" }
        let dispatched = Mutex(false)
        try await recheck()
        do {
            let response = try await transport.send(endpoint,url:url,method:plan.method,headers:headers,
                body:body,limit:plan.maxBytes,timeout:15,beforeWrite:{
                    try await recheck()
                    if plan.method != "GET" { dispatched.withLock { $0 = true } }
                })
            if [400,401,403,404,405,409,412,413,415,422,429].contains(response.status) {
                dispatched.withLock { $0 = false }
            }
            try await recheck()
            let result = try project(response,secret:secret)
            try await recheck()
            return result
        } catch {
            if dispatched.withLock({ $0 }) { throw ComponentAdapterError.unknown }
            switch error as? ServiceTransportError {
            case .limit: throw ComponentAdapterError.limit
            case .connection, .timeout: throw ComponentAdapterError.unavailable
            default: throw error
            }
        }
    }

    func project(_ response: ServiceResponse, secret: HostAccountSecret) throws -> CJ {
        try response.requireSuccess()
        guard response.body.count <= plan.maxBytes else { throw ComponentAdapterError.limit }
        guard response.status == 200 || (plan.method == "POST" && response.status == 201),
              OAuthStandardService.isJSON(response),
              let root = try? ComponentJSONDocument.decode(response.body,path:"service",maxDepth:16),
              root.objectValue != nil, root["error"] == nil, root["errors"] == nil,
              root["success"] != .bool(false) else { throw ComponentAdapterError.invalid }
        let credentials = [secret.access,secret.refresh].compactMap { $0 }
        func scalar(_ value: CJ) throws {
            switch value {
            case .string(let text):
                guard text.utf8.count <= 32 << 10, ComponentContentText.safe(text) else { throw ComponentAdapterError.invalid }
                guard !credentials.contains(where:{ text.range(of:$0,options:.literal) != nil })
                else { throw ComponentAdapterError.denied }
            case .number(let number):
                guard abs(number) <= 9_007_199_254_740_991 else { throw ComponentAdapterError.invalid }
                guard !credentials.contains(where:{ Double($0) == number }) else { throw ComponentAdapterError.denied }
            case .bool: break
            default: throw ComponentAdapterError.invalid
            }
        }
        func field(_ key: String, in value: CJ) throws -> CJ? {
            guard let object = value.objectValue else { throw ComponentAdapterError.invalid }
            guard let i = object.index(forKey:key) else { return nil }
            guard object[i].key.utf8.elementsEqual(key.utf8) else { throw ComponentAdapterError.invalid }
            return object[i].value
        }
        func record(_ row: CJ) throws -> CJ {
            var fields = [String:CJ]()
            guard row["error"] == nil, row["errors"] == nil else { throw ComponentAdapterError.invalid }
            for key in plan.fields {
                guard let value = try field(key,in:row), value != .null else { continue }
                try scalar(value)
                fields[key] = value
            }
            guard !fields.isEmpty else { throw ComponentAdapterError.invalid }
            return .object(fields)
        }
        let result: CJ
        if let key = plan.result {
            guard let rows = try field(key,in:root)?.arrayValue else { throw ComponentAdapterError.invalid }
            guard rows.count <= rowLimit else { throw ComponentAdapterError.limit }
            var fields: [String:CJ] = [key:.array(try rows.map(record))]
            if let page = plan.pagination, let next = try field(page.next,in:root), next != .null {
                try scalar(next)
                guard try Self.opaque(next) != cursor else { throw ComponentAdapterError.invalid }
                fields[page.next] = next
            }
            result = .object(fields)
        } else {
            result = try record(root)
        }
        try ComponentSchema.check(result,output)
        guard try JSONEncoder().encode(result).count <= plan.maxBytes else { throw ComponentAdapterError.limit }
        return result
    }
}
