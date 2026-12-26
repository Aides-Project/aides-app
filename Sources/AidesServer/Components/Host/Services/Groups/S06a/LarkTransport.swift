import AidesCore
import Foundation

struct LarkRetry: Error, Equatable {
    let seconds: Int
}

actor LarkGate {
    static let shared = LarkGate()
    private var deadlines = [UUID:ContinuousClock.Instant]()
    private var pending = Set<String>()

    func check(_ generation: UUID, now: ContinuousClock.Instant = .now) throws {
        guard let deadline = deadlines[generation] else { return }
        if deadline <= now { deadlines[generation] = nil; return }
        let left = (deadline - now).components
        throw LarkRetry(seconds:Int(left.seconds) + (left.attoseconds > 0 ? 1 : 0))
    }

    func delay(_ generation: UUID, seconds: Int, now: ContinuousClock.Instant = .now) {
        deadlines = deadlines.filter { $0.value > now }
        deadlines[generation] = max(deadlines[generation] ?? now,now + .seconds(seconds))
    }

    /// No queue and no replay. A second device must reopen the changed file.
    func write(_ api: LarkAPI, tables: LarkAPI.Tables) async throws -> CJ {
        guard let id = api.input["file"]?.stringValue, LarkAPI.valid(id) else { throw ComponentAdapterError.invalid }
        let key = [api.region.rawValue,api.tenant,id].joined(separator:".")
        guard pending.insert(key).inserted else { throw ComponentAdapterError.conflict }
        defer { pending.remove(key) }
        return try await api.perform(tables:tables)
    }
}

extension LarkRegion {
    static func decode(_ response: ServiceResponse, rejected: () -> Void = {}) throws -> CJ {
        let retry = LarkRetry(seconds:min(86_400,max(1,response.retryAfter ?? 30)))
        if [429,503].contains(response.status) { throw retry }
        if [401,403,404].contains(response.status) { throw ComponentAdapterError.denied }
        if [409,412].contains(response.status) { throw ComponentAdapterError.conflict }
        guard [200,400].contains(response.status), OAuthStandardService.isJSON(response),
              let envelope = try? ComponentJSONDocument.decode(response.body,path:"regional collaboration",maxDepth:32,
                  unsignedNumberKeys:["code","revision_id","document_revision_id","block_type"]),
              let code = envelope["code"]?.intValue
        else { throw ComponentAdapterError.invalid }
        switch code {
        case 0:
            guard response.status == 200, envelope["error"] == nil, envelope["errors"] == nil,
                  let value = envelope["data"], value.objectValue != nil
            else { throw ComponentAdapterError.invalid }
            return value
        // Base reports a refused concurrent write inside an HTTP 200.
        // Clear dispatch only on a definitive refusal of this write itself.
        case 99991400, 99991401, 1254290:
            rejected()
            throw retry
        case 1771005: throw retry
        case 1770021, 1254291:
            rejected()
            throw ComponentAdapterError.conflict
        case 1770032, 1254302, 1254303, 99991661...99991699:
            rejected()
            throw ComponentAdapterError.denied
        default: throw ComponentAdapterError.failed
        }
    }

    func execute(_ session: ServiceSession, tables: LarkAPI.Tables) async throws -> CJ {
        let request = session.request, route = session.route
        try session.requireSelectedPurposes()
        let account = try session.principal()
        guard account.method == "oauth", account.origin == origin,
              account.entry == rawValue, account.declaration == rawValue,
              account.endpoint == nil, !account.privateNetwork, !account.expired,
              account.installation.uuidString == request.binding.component, request.binding.entry == rawValue,
              request.profile == rawValue, route.profile == rawValue, route.origin == origin,
              request.operation["connection"] == .string(rawValue), request.conditional == nil,
              route.scopes.contains("folder.read"), route.scopes.isSubset(of:account.scopes),
              try session.endpoint().url().absoluteString == origin else { throw ComponentAdapterError.denied }
        let binding = try TaskBasis.fingerprint([account.workspace.uuidString,account.installation.uuidString,
            account.id.uuidString,account.generation.uuidString,request.binding.id.uuidString,
            request.binding.generation?.uuidString ?? "",String(request.binding.version)])
        let gate = LarkGate.shared
        let api = try LarkAPI(region:self,operation:route.operation,input:request.input,selector:request.selector,
                              settings:request.settings,subject:account.subject,binding:binding,caller:request.caller,
                              requestID:request.id) { command,path,query in
            try session.requireSelectedPurposes()
            try await gate.check(account.generation)
            let response = try await session.send(command,path:["open-apis"] + path,query:query)
            do {
                switch command {
                case .post, .replace:
                    if [400,401,403,404,429].contains(response.status) { session.rejectSpecializedMutation() }
                    return try Self.decode(response,rejected:session.rejectSpecializedMutation)
                default: return try Self.decode(response)
                }
            } catch let retry as LarkRetry {
                await gate.delay(account.generation,seconds:retry.seconds)
                throw retry
            }
        }
        if route.action == "read" { return try await api.read(tables:tables) }
        do { return try await gate.write(api,tables:tables) }
        catch is LarkRetry { throw ComponentAdapterError.unavailable }
    }
}

extension LarkAPI {
    typealias Tables = @Sendable (LarkAPI, LarkFile) async throws -> CJ

    func perform(tables: Tables) async throws -> CJ {
        try await identify()
        switch operation {
        case "search": return try await search()
        case "blocks": return try await blocks(selectedFile("docx"))
        case "append": return try await append(selectedFile("docx"))
        case "tables","views","fields","records","create","update":
            return try await tables(self,selectedFile("bitable"))
        default: throw ComponentAdapterError.denied
        }
    }

    func read(tables: Tables) async throws -> CJ {
        do { return try await perform(tables:tables) }
        catch let retry as LarkRetry {
            return result([],extra:["status":.string("rateLimited"),"retryAfter":.int(retry.seconds)])
        } catch let error as ServiceTransportError where error == .connection || error == .timeout {
            return result([],extra:["status":.string("offline")])
        }
    }
}
