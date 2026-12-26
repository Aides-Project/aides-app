import AidesCore
import Foundation

struct ConfluenceRetry: Error, Equatable {
    let seconds: Int
}

actor ConfluenceGate {
    static let shared = ConfluenceGate()
    private var writes = Set<String>()
    private var pauses = [UUID:ContinuousClock.Instant]()

    // A failed or uncertain POST must never reuse a parent-page approval.
    // Keep only opaque digests with bounded lifetimes. A host restart fails closed.
    private var reviews = [String:(fingerprint:String,expiry:ContinuousClock.Instant)]()

    func issue(_ fingerprint: String, now: ContinuousClock.Instant = .now) throws -> String {
        reviews = reviews.filter { $0.value.expiry > now }
        guard reviews.count < 1024 else { throw ComponentAdapterError.limit }
        let token = try TaskBasis.fingerprint([UUID().uuidString,fingerprint])
        reviews[token] = (fingerprint,now + .seconds(600))
        return token
    }

    func consume(_ token: String, matching fingerprint: String, now: ContinuousClock.Instant = .now) throws {
        guard let entry = reviews[token], entry.expiry > now, entry.fingerprint == fingerprint
        else { throw ComponentAdapterError.conflict }
        reviews[token] = nil
    }

    func commit(_ api: ConfluenceAPI, space: ConfluenceAPI.Space) async throws -> CJ {
        let key = api.scope.cloud + "." + api.scope.id
        guard writes.insert(key).inserted else { throw ComponentAdapterError.conflict }
        defer { writes.remove(key) }
        return try await api.commit(space)
    }

    func waitIfLimited(_ generation: UUID, now: ContinuousClock.Instant = .now) throws {
        try Task.checkCancellation()
        if let until = pauses[generation], until > now {
            let delta = (until - now).components
            throw ConfluenceRetry(seconds:Int(delta.seconds) + (delta.attoseconds > 0 ? 1 : 0))
        }
    }

    func pause(_ generation: UUID, seconds: Int, now: ContinuousClock.Instant = .now) {
        pauses = pauses.filter { $0.value > now }
        pauses[generation] = max(pauses[generation] ?? now,now + .seconds(seconds))
    }
}

enum GroupS04: ServiceAdapter {
    static let routes = ConfluenceScope.routes

    static func decode(_ response: ServiceResponse, sites: Bool = false) throws -> CJ {
        if response.status == 404 { throw ConfluenceMissing() }
        if [429,503].contains(response.status) {
            throw ConfluenceRetry(seconds:min(86400,max(1,response.retryAfter ?? 60)))
        }
        try response.requireSuccess()
        guard [200,201].contains(response.status), OAuthStandardService.isJSON(response)
        else { throw ComponentAdapterError.invalid }
        // accessible-resources returns a top-level array. Preserve strict
        // duplicate-key checks inside each item and reject extra members.
        let data = sites ? Data("{\"sites\":".utf8) + response.body + Data("}".utf8) : response.body
        guard let value = try? ComponentJSONDocument.decode(data,path:"confluence",unsignedNumberKeys:["number","size"]),
              value["error"] == nil, value["errors"] == nil else { throw ComponentAdapterError.invalid }
        if sites {
            guard value.objectValue?.count == 1, let entries = value["sites"]?.arrayValue,
                  entries.count <= 1024 else { throw ComponentAdapterError.invalid }
            return .array(entries)
        }
        return value
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let route = session.route, request = session.request
        try route.requirePurposes(request.purposeGrant)
        let account = try session.principal()
        guard route.profile == "confluence", request.profile == route.profile,
              account.method == "oauth", account.origin == ConfluenceScope.origin,
              account.entry == route.profile, account.declaration == route.profile, account.endpoint == nil,
              !account.expired, !account.privateNetwork, request.conditional == nil,
              account.installation.uuidString == request.binding.component, request.binding.entry == route.profile,
              request.operation["connection"] == .string(route.profile),
              try session.endpoint().url().absoluteString == ConfluenceScope.origin else { throw ComponentAdapterError.denied }
        let binding = try TaskBasis.fingerprint([account.workspace.uuidString,account.installation.uuidString,
            account.id.uuidString,account.generation.uuidString,request.binding.id.uuidString,
            request.binding.generation?.uuidString ?? "",String(request.binding.version)])
        let scope = try ConfluenceScope(route.operation,input:request.input,selector:request.selector,
            settings:request.settings,caller:request.caller,scopes:account.scopes,subject:account.subject,binding:binding)
        let gate = ConfluenceGate.shared
        let api = ConfluenceAPI(scope:scope) { command,path,query in
            try await gate.waitIfLimited(account.generation)
            let reply = try await session.send(command,path:path,query:query,limit:1 << 20)
            if [400,401,403,404,422,429].contains(reply.status) {
                switch command {
                case .post,.replace: session.rejectSpecializedMutation()
                default: break
                }
            }
            do { return try decode(reply,sites:path == ["oauth","token","accessible-resources"]) }
            catch let retry as ConfluenceRetry {
                await gate.pause(account.generation,seconds:retry.seconds)
                throw retry
            }
        }
        return try await run(api)
    }

    static func run(_ api: ConfluenceAPI) async throws -> CJ {
        let scope = api.scope
        let gate = ConfluenceGate.shared
        let reading = !["save","publish","update"].contains(scope.operation)
        do {
            let space = try await api.authorize()
            switch scope.operation {
            case "tree","search","recent": return try await api.listing(space)
            case "detail","draft","diff": return try await api.detail(space)
            case "review": return try await api.preview(space)
            default: return try await gate.commit(api,space:space)
            }
        } catch is ConfluenceMissing { throw ComponentAdapterError.denied }
        catch let retry as ConfluenceRetry {
            guard reading else { throw ComponentAdapterError.unavailable }
            return .object(["status":.string("rateLimited"),"resource":.string(scope.resource),
                            "items":.array([]),"retryAfter":.int(retry.seconds)])
        } catch let error as ServiceTransportError where reading && [.connection,.timeout].contains(error) {
            return .object(["status":.string("offline"),"resource":.string(scope.resource),"items":.array([])])
        }
    }
}
