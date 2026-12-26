import AidesCore
import Foundation

struct MastodonAccess: Sendable {
    static let origin = "https://mastodon.invalid"
    static let routes: [ServiceRoute] = {
        func route(_ operation: String, _ action: String, _ scopes: Set<String>,
                   _ inputs: Set<String>, optional: Set<String> = []) -> ServiceRoute {
            ServiceRoute(profile: "mastodon", operation: operation, action: action, origin: origin,
                endpoint: .bound, methods: ["oauth"], scopes: scopes.union(["profile"]), callers: ["view"],
                inputs: inputs.union(["resource"]), optionalScopes: optional, uses: [.display])
        }
        let filters: Set<String> = ["author", "query", "page"]
        let draft: Set<String> = ["body", "visibility", "language", "warning", "authorship"]
        let selection: Set<String> = ["id", "author", "version"]
        return [
            route("home", "read", ["timeline"], filters),
            route("bookmarks", "read", ["bookmarks"], filters),
            route("detail", "read", ["timeline"], ["id"]),
            route("preview", "read", [], draft),
            route("bookmark", "update", ["timeline", "save"], selection),
            route("unbookmark", "update", ["timeline", "save"], selection),
            route("post", "create", ["publish"], draft.union(["mentions", "review"]), optional: ["timeline"])
        ]
    }()

    let site: ServiceInstance
    let account: String
    let owner: String
    let resource: String
    let identity: String
    let operation: String
    let input: CJ
    let canRead: Bool

    init(endpoint: ServiceEndpoint, subject: String, generation: UUID, binding: String, scopes: Set<String>,
         operation: String, selector: String?, input: CJ) throws {
        site = try ServiceInstance(endpoint: endpoint)
        let host = endpoint.host
        let id = String(subject.split(separator: ":").last ?? "")
        guard !endpoint.privateNetwork, host.split(separator: ".").last?.contains(where: \.isLetter) == true,
              try endpoint.url().absoluteString == "https://" + host,
              subject == host + ":" + id, Self.numeric(id),
              let selector, selector == "mastodon.\(host).\(id)", input["resource"] == .string(selector),
              let route = Self.routes.first(where: { $0.operation == operation }),
              let fields = input.objectValue, route.inputs.isSuperset(of: fields.keys),
              fields.values.allSatisfy({ $0.stringValue != nil }),
              route.scopes.isSubset(of: scopes),
              scopes.isSubset(of: ["profile", "timeline", "bookmarks", "save", "publish"])
        else { throw ComponentAdapterError.denied }
        account = subject
        owner = id
        resource = selector
        self.operation = operation
        self.input = input
        identity = try TaskBasis.fingerprint([subject, generation.uuidString, binding])
        canRead = scopes.contains("timeline")
    }

    init(_ session: ServiceSession) throws {
        try session.requireSelectedPurposes()
        let request = session.request
        let account = try session.principal()
        guard request.caller == "view", account.method == "oauth", !account.expired,
              account.entry == "mastodon", account.declaration == "mastodon",
              account.origin == Self.origin, !account.privateNetwork,
              account.endpoint == (try session.endpoint().url().absoluteString),
              let selector = request.selector, request.settings["resources"]?.strings.contains(selector) == true
        else { throw ComponentAdapterError.denied }
        try self.init(endpoint: session.endpoint(), subject: account.subject, generation: account.generation,
            binding: TaskBasis.fingerprint(request.binding), scopes: account.scopes, operation: session.route.operation,
            selector: selector, input: request.input)
    }

    static func numeric(_ value: String) -> Bool {
        value.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil
    }

    static func checked(_ value: String, bytes: Int) throws -> String {
        guard value.utf8.count <= bytes, !value.unicodeScalars.contains(where: {
            $0.properties.isBidiControl || ($0.value != 10 && $0.properties.generalCategory == .control)
        }) else { throw ComponentAdapterError.invalid }
        return value
    }

    func output(_ items: [CJ], status: String? = nil, next: Int? = nil, retry: Int? = nil) -> CJ {
        var result: [String: CJ] = [
            "status": .string(status ?? (items.isEmpty ? "empty" : "ok")), "resource": .string(resource),
            "instance": .string(site.endpoint.host), "account": .string(account),
            "asOf": .string(Date.now.ISO8601Format()), "items": .array(items)
        ]
        if let next { result["next"] = .string(String(next)) }
        if let retry { result["retryAfter"] = .int(retry) }
        return .object(result)
    }
}
