import AidesCore
import Foundation

enum EcoN13: ServiceAdapter {
    static func identity(_ proof: OAuthProof, clientID: String) async throws -> String {
        try await TraktIdentity.verify(proof, clientID: clientID)
    }

    static let routes: [ServiceRoute] = {
        func route(_ operation: String, _ fields: Set<String>, _ action: String = "read") -> ServiceRoute {
            let local = operation == "shortlist"
            return ServiceRoute(profile: "trakt", operation: operation, action: action, origin: TraktIdentity.origin,
                endpoint: .official(TraktIdentity.origin), methods: ["oauth"], scopes: ["public"],
                callers: local ? ["view","agent"] : operation == "upnext" ? ["view","widget"] : ["view"],
                inputs: fields.union(["resource"]), uses: local ? [.display,.localModel] : [.display])
        }
        let target: Set<String> = ["key","title","version"]
        return [
            route("watchlist", ["kind","page"]), route("shortlist", ["minutes","page","list"]),
            route("lists", ["page"]), route("listitems", ["query","kind","page"]),
            route("search", ["kind","query","year","page"]), route("detail", ["query"]),
            route("ratings", ["kind","page"]), route("history", ["kind","page"]),
            route("upnext", ["page"]), route("episodes", ["query","season","page"]), route("limits", []),
            route("add", target, "update"), route("remove", target, "update"),
            route("rate", target.union(["score"]), "update"),
            route("watched", target.union(["mode"]), "create"),
            route("undo", target.union(["play","watchedAt"]), "update")
        ]
    }()

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let account = try session.principal(), request = session.request, route = session.route
        try await session.check()
        let state = await request.store.snapshot()
        let provider = try OAuthServiceRead.provider(for: account, binding: request.binding,
                                                      operation: request.operation, in: state)
        guard let profile = provider.standard, profile.native, profile.component == "movies", profile.id == "trakt",
              account.entry == "trakt", account.scopes == ["public"], request.selector == "me",
              request.settings["resources"] == .array([.string("me")]), request.input["resource"] == .string("me"),
              request.caller != "agent" || (route.operation == "shortlist" && request.localModel == true),
              request.caller != "widget" || request.input["page"] == .string("1") else {
            throw ComponentAdapterError.denied
        }
        let fields = try TraktIdentity.headers(profile.clientID)
        let api = TraktAPI(subject: account.subject, generation: account.generation, now: .now) { path, query, body in
            try await TraktTraffic.shared.check(account.generation)
            let result = try await session.send(body ?? .get, path: path, query: query, headers: fields)
            if body != nil && [400,401,403,404,420,422,423,426,429].contains(result.status) {
                session.rejectSpecializedMutation()
            }
            if result.status == 429 {
                await TraktTraffic.shared.delay(account.generation, seconds: result.retryAfter ?? 60)
            }
            return result
        }
        do {
            if route.action == "read" {
                return try await api.read(route.operation, request.input, caller: request.caller)
            }
            return try await TraktTraffic.shared.mutate(api, operation: route.operation, input: request.input)
        } catch let failure as ServiceTransportError where route.action == "read" && [.connection,.timeout].contains(failure) {
            return TraktAPI.result([], status: "offline")
        } catch let failure as TraktAccess where route.action == "read" {
            return TraktAPI.result([], status: failure.rawValue)
        }
    }
}

enum TraktAccess: String, Error { case rateLimited, restricted, notFound, unavailable }

/// No queue or retries. Writes that race another approval must reload their basis.
actor TraktTraffic {
    static let shared = TraktTraffic()
    private var changes = Set<String>()
    private var delays = [UUID: Date]()

    func check(_ id: UUID) throws {
        try Task.checkCancellation()
        if let deadline = delays[id], deadline > .now { throw TraktAccess.rateLimited }
        delays[id] = nil
    }

    func delay(_ id: UUID, seconds: Int) {
        delays = delays.filter { $0.value > .now }
        delays[id] = max(delays[id] ?? .now, Date.now.addingTimeInterval(Double(max(1, seconds))))
    }

    func mutate(_ api: TraktAPI, operation: String, input: CJ) async throws -> CJ {
        guard changes.insert(api.subject).inserted else { throw ComponentAdapterError.conflict }
        defer { changes.remove(api.subject) }
        do { return try await api.write(operation, input) }
        catch TraktAccess.rateLimited { throw ComponentAdapterError.limit }
        catch TraktAccess.restricted { throw ComponentAdapterError.denied }
        catch TraktAccess.notFound { throw ComponentAdapterError.conflict }
        catch TraktAccess.unavailable { throw ComponentAdapterError.unavailable }
    }
}
