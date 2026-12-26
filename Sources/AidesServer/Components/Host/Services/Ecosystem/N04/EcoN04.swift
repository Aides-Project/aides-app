import AidesCore
import Foundation

enum EcoN04: MCPAuthorizationSource {
    /// Public registration AND the precise search descriptor must be reviewed
    /// together. Login data and package updates cannot populate these pins.
    private static let approved: (oauth: MCPAuthorization, search: ReadwiseSearch)? = nil
    static var reviewedMCP: [MCPAuthorization] { approved.map { [$0.oauth] } ?? [] }
    static let queryVersion = "readwise-export-v1"

    private static func route(_ operation: String, _ inputs: Set<String> = [], action: String = "read",
                              callers: Set<String> = ["view", "agent"], uses: Set<DataPurpose> = [.display, .localModel]) -> ServiceRoute {
        let writing = action == "create" || action == "update"
        return ServiceRoute(profile: "readwise", operation: operation, action: action, origin: "https://readwise.io",
                            endpoint: .official("https://readwise.io/api/v2"), methods: ["token"],
                            scopes: writing ? ["highlights.read", "highlights.write"] : ["highlights.read"],
                            callers: callers, inputs: inputs, uses: uses)
    }

    static let routes = [
        route("books", ["page", "source", "tag"]),
        route("highlights", ["page", "book", "tag", "after", "before"]),
        route("review", callers: ["widget"], uses: [.display]),
        route("createhighlight", ["title", "text"], action: "create", callers: ["view"], uses: [.display]),
        route("editnote", ["id","book","version","text","old","note"], action: "update", callers: ["view"], uses: [.display]),
        route("refresh", action: "refresh", callers: ["automation"], uses: [.display, .automation, .storage]),
        route("syncstatus", callers: ["view"], uses: [.display]),
        ServiceRoute(profile: "readwiseagent", operation: "mcpsearch", action: "read", origin: "https://mcp2.readwise.io",
                     endpoint: .official("https://mcp2.readwise.io"), methods: ["oauth"], scopes: ["highlights.search"],
                     callers: ["agent"], inputs: ["query"], uses: [.display, .localModel])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let route = session.route, account = try session.principal(), input = session.request.input
        guard session.request.selector == "library", account.entry == route.profile, account.declaration == route.profile,
              session.request.binding.entry == route.profile, session.request.settings["resources"] == .array([.string("library")]),
              account.origin == route.origin, route.methods.contains(account.method), route.scopes.isSubset(of: account.scopes),
              input.objectValue?.values.allSatisfy({ $0.stringValue != nil }) == true
        else { throw ComponentAdapterError.denied }
        if route.profile == "readwiseagent" {
            guard route.operation == "mcpsearch", session.request.caller == "agent" else { throw ComponentAdapterError.denied }
            return try await ReadwiseSearch.run(input, review: approved?.search) { tool, pin, arguments in
                try await session.remoteMCP(path: ["mcp"], tool: tool, schemaDigest: pin, arguments: arguments)
            }
        }
        guard route.profile == "readwise" else { throw ComponentAdapterError.denied }
        if route.operation == "syncstatus" {
            guard let snapshot = try await session.cachedSync(operation: "refresh", input: .object([:]), queryVersion: queryVersion),
                  let count = snapshot.result["count"]?.intValue else { return .object(["status": .string("empty")]) }
            let stamp = Date(timeIntervalSince1970: TimeInterval(snapshot.lastRefresh)).ISO8601Format()
            return .object(["status": .string(snapshot.stale ? "stale" : "ok"), "count": .int(count), "asOf": .string(stamp)])
        }
        let api = ReadwiseV2 { command, path, query in
            try await ReadwiseThrottle.shared.check(account.generation)
            let reply = try await session.send(command, path: path, query: query, trailingSlash: true)
            if [400,401,402,403,404,422,429].contains(reply.status) {
                switch command {
                case .post, .patch: session.rejectSpecializedMutation()
                default: break
                }
            }
            if reply.status == 429 {
                await ReadwiseThrottle.shared.pause(account.generation, seconds: reply.retryAfter ?? 60)
            }
            return reply
        }
        do {
            try await api.verify()
            switch route.operation {
            case "books", "highlights": return try await api.list(input, books: route.operation == "books")
            case "review": return try await api.review()
            case "createhighlight", "editnote":
                return try await ReadwiseWriteGate.shared.perform(account.generation) {
                    if route.operation == "createhighlight" { return try await api.create(input) }
                    return try await api.edit(input)
                }
            case "refresh":
                return try await session.syncWithRows(queryVersion: queryVersion, mode: .delta) { cursor, committed in
                    try await api.export(cursor, committed: committed)
                } project: { rows in .object(["count": .int(rows.count)]) }
            default: throw ComponentAdapterError.denied
            }
        } catch let error as ReadwiseIssue {
            if route.action != "read" {
                switch error {
                case .restricted, .subscription: throw ComponentAdapterError.denied
                case let .throttled(seconds) where route.action == "refresh": throw SyncFailure.rateLimited(seconds: seconds)
                default: throw ComponentAdapterError.unavailable
                }
            }
            switch error {
            case .subscription: return ReadwiseV2.result([], status: "subscription")
            case .restricted: return ReadwiseV2.result([], status: "restricted")
            case .unavailable: return ReadwiseV2.result([], status: "unavailable")
            case let .throttled(seconds): return ReadwiseV2.result([], status: "rateLimited", retry: seconds)
            }
        } catch let error as ServiceTransportError where route.action == "read" && [.connection, .timeout].contains(error) {
            return ReadwiseV2.result([], status: "offline")
        }
    }
}

private actor ReadwiseThrottle {
    static let shared = ReadwiseThrottle()
    private var until: [UUID: ContinuousClock.Instant] = [:]

    func check(_ generation: UUID) throws {
        let now = ContinuousClock.now
        guard let deadline = until[generation], deadline > now else { return }
        throw ReadwiseIssue.throttled(Int((deadline - now).components.seconds) + 1)
    }

    func pause(_ generation: UUID, seconds: Int) {
        let now = ContinuousClock.now
        until = until.filter { $0.value > now }
        until[generation] = max(until[generation] ?? now, now + .seconds(min(max(1, seconds), 86_400)))
    }
}
