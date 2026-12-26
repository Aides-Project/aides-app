import AidesCore
import Foundation

/// Do not queue competing edits to the same board or replay a failed
/// provider request. Keep no board content or token in this process gate.
actor MiroGate {
    static let shared = MiroGate()
    private var active = Set<String>()
    private var cooldown = [UUID:ContinuousClock.Instant]()

    func write(_ api: MiroAPI) async throws -> CJ {
        let board = api.scope.board
        guard active.insert(board).inserted else { throw ComponentAdapterError.conflict }
        defer { active.remove(board) }
        return try await api.runWrite()
    }

    func check(_ generation: UUID, now: ContinuousClock.Instant = .now) throws {
        try Task.checkCancellation()
        guard let end = cooldown[generation] else { return }
        guard end > now else { cooldown[generation] = nil; return }
        let left = (end - now).components
        throw MiroThrottle(seconds: Int(left.seconds) + (left.attoseconds > 0 ? 1 : 0))
    }

    func delay(_ generation: UUID, seconds: Int, now: ContinuousClock.Instant = .now) {
        cooldown = cooldown.filter { $0.value > now }
        cooldown[generation] = max(cooldown[generation] ?? now, now + .seconds(min(86400, max(1, seconds))))
    }
}

enum GroupS05: ServiceAdapter {
    static let routes = MiroScope.routes

    static func decode(_ response: ServiceResponse, wire: MiroWire) throws -> CJ {
        if [429,503].contains(response.status) {
            throw MiroThrottle(seconds: min(86400, max(1, response.retryAfter ?? 60)))
        }
        if [401,403,404].contains(response.status) { throw ComponentAdapterError.denied }
        if case .move = wire, [400,409,412,422,423].contains(response.status) {
            throw MiroRejected(code: response.status)
        }
        try response.requireSuccess()
        let expected: Int
        if case .create = wire { expected = 201 } else { expected = 200 }
        guard response.status == expected, OAuthStandardService.isJSON(response),
              let json = try? ComponentJSONDocument.decode(response.body, path: "miro", maxDepth: 20),
              json.objectValue != nil, json["error"] == nil, json["errors"] == nil
        else { throw ComponentAdapterError.invalid }
        return json
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try session.requireSelectedPurposes()
        let account = try session.principal(), request = session.request, route = session.route
        guard request.profile == "miro", route.profile == "miro", request.binding.entry == "miro",
              account.method == "oauth", account.origin == MiroScope.origin,
              account.entry == "miro", account.declaration == "miro",
              !account.expired, !account.privateNetwork, account.endpoint == nil,
              account.installation.uuidString == request.binding.component,
              request.operation["connection"] == .string("miro"), request.conditional == nil,
              try session.endpoint().url().absoluteString == MiroScope.origin
        else { throw ComponentAdapterError.denied }
        let binding = try TaskBasis.fingerprint([account.workspace.uuidString, account.installation.uuidString,
            account.id.uuidString, account.generation.uuidString, request.binding.area.uuidString,
            request.binding.id.uuidString, request.binding.generation?.uuidString ?? "", String(request.binding.version)])
        let scope = try MiroScope(route.operation, input: request.input, selector: request.selector,
            settings: request.settings, caller: request.caller, scopes: account.scopes, subject: account.subject,
            binding: binding)
        let gate = MiroGate.shared
        let api = MiroAPI(scope: scope, send: { wire in
            try session.requireSelectedPurposes()
            try await gate.check(account.generation)
            let response: ServiceResponse
            switch wire {
            case let .get(path, query):
                response = try await session.send(.get, path: path, query: query, limit: 1 << 20)
            case let .create(path, data):
                response = try await session.send(.post(data), path: path, limit: 128 << 10)
            case let .edit(path, data):
                response = try await session.send(.patch(data), path: path, limit: 128 << 10)
            case .move(let patch):
                response = try await session.miroPosition(patch)
            }
            if [400,401,403,404,422,423,429].contains(response.status) {
                switch wire {
                case .create, .edit: session.rejectSpecializedMutation()
                default: break
                }
            }
            do {
                return try decode(response, wire: wire)
            } catch let delay as MiroThrottle {
                await gate.delay(account.generation, seconds: delay.seconds)
                throw delay
            }
        }, confirm: { patch, fresh in
            try session.confirmMiroPosition(patch, readback: fresh)
        })
        do {
            let result = try await route.action == "read" ? api.runRead() : gate.write(api)
            try session.requireSelectedPurposes()
            return result
        } catch let delay as MiroThrottle {
            guard route.action == "read" else { throw ComponentAdapterError.unavailable }
            return api.result("rateLimited", fields: ["retryAfter":.int(delay.seconds)])
        } catch let error as ServiceTransportError where route.action == "read" && [.timeout,.connection].contains(error) {
            return api.result("offline")
        }
    }
}
