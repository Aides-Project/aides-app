import AidesCore
import Foundation
import Vapor

func registerAppleBridgeRoutes(_ api: RoutesBuilder, service: AidesService) {
    api.on(.POST, "apple-devices", body: .collect(maxSize: "1kb")) { request in
        _ = try await service.authenticatedDevice(request)
        let query = try decode(AppleDiscovery.self, request)
        let devices = await AppleBroker.shared.devices(in: service.store)
        guard await service.store.snapshot().workspaceID == query.workspace else { throw Abort(.forbidden) }
        _ = try await service.authenticatedDevice(request)
        return try json(devices)
    }
    api.on(.POST, "apple-bridge", body: .collect(maxSize: "1100kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let call = try decode(AppleBridgeCall.self, request)
        let reply = try await AppleBroker.shared.receive(call, from: device, in: service.store)
        _ = try await service.authenticatedDevice(request)
        return try json(reply)
    }
}

extension AppleBridgeCall {
    func checkEnvelope() throws {
        guard version == 1 else { throw Abort(.upgradeRequired) }
        switch action {
        case .register, .poll:
            guard ticket == nil, lease == nil, result == nil, action == .poll || capabilities != nil
            else { throw Abort(.badRequest) }
            try capabilities?.validate()
        case .claim, .check, .complete:
            guard capabilities == nil, ticket != nil, (lease == nil) == (action == .claim),
                  (result != nil) == (action == .complete) else { throw Abort(.badRequest) }
            if let result {
                guard (result.value != nil) != (result.failure != nil) else { throw Abort(.badRequest) }
                if let value = result.value {
                    guard value.objectValue != nil else { throw Abort(.badRequest) }
                    guard try JSONEncoder().encode(value).count <= 1 << 20 else { throw Abort(.payloadTooLarge) }
                }
            }
        case .disconnect:
            guard capabilities == nil, ticket == nil, lease == nil, result == nil else { throw Abort(.badRequest) }
        }
    }
}

extension AppleCapabilities {
    fileprivate func validate() throws {
        guard (try? PackageContract.supports(AppleRoute.minimum, host: version)) == true
        else { throw Abort(.upgradeRequired) }
        guard (1...96).contains(os.utf8.count), os.rangeOfCharacter(from: .controlCharacters) == nil,
              services.count <= 32, Set(services.map(\.profile)).count == services.count else { throw Abort(.badRequest) }
        for service in services {
            guard AppleRoute.all.contains(where: { $0.profile == service.profile }),
                  Set(service.operations).count == service.operations.count,
                  service.operations.allSatisfy({ AppleRoute.resolve(profile: service.profile, operation: $0) != nil }),
                  (service.version?.utf8.count ?? 0) <= 96,
                  service.version?.rangeOfCharacter(from: .controlCharacters) == nil else { throw Abort(.badRequest) }
        }
    }

    func permit(_ invocation: AppleInvocation) throws {
        switch session {
        case .interactive: break
        case .locked: throw AppleFailure.locked
        case .headless: throw AppleFailure.headless
        }
        guard let service = services.first(where: { $0.profile == invocation.profile })
        else { throw AppleFailure.unsupported }
        guard service.access != .unavailable else { throw AppleFailure.unavailable }
        let requested = invocation.authorization ? invocation.input["actions"]?.strings ?? [] : [invocation.operation]
        guard !requested.isEmpty, Set(requested).isSubset(of: service.operations) else { throw AppleFailure.unsupported }
        switch service.access {
        case .restricted, .denied:
            throw AppleFailure.unauthorized
        case .notDetermined where !invocation.authorization:
            throw AppleFailure.unauthorized
        case .writeOnly where !invocation.authorization:
            guard AppleRoute.resolve(profile: invocation.profile, operation: invocation.operation)?.action == "create"
            else { throw AppleFailure.unauthorized }
        default:
            break // The target checks the live, potentially narrower permission for this resource.
        }
    }
}

extension AppleInvocation {
    func checkEnvelope() throws {
        guard try Self.fitsInputBudget(input, profile:profile, operation:operation) else { throw AppleFailure.tooLarge }
        guard !component.isEmpty, component.utf8.count <= 256 else { throw AppleFailure.invalid }
        if authorization {
            guard operation == "selectSource", caller == "view", !mutation, resource.isEmpty,
                  input.objectValue?.count == 1, let actions = input["actions"]?.strings,
                  !actions.isEmpty, actions.count == input["actions"]?.list.count, Set(actions).count == actions.count,
                  actions.allSatisfy({ AppleRoute.resolve(profile: profile, operation: $0) != nil }) else {
                throw AppleFailure.invalid
            }
        } else {
            guard !resource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, resource.utf8.count <= 1024,
                  !resource.hasPrefix("/"), !resource.hasPrefix("~"), !resource.contains("://"),
                  resource.rangeOfCharacter(from: .controlCharacters) == nil,
                  let route = AppleRoute.resolve(profile: profile, operation: operation),
                  route.callers.contains(caller), route.requiresApproval == mutation,
                  !mutation || approver != nil, input["resource"] == nil, route.accepts(input: input) else { throw AppleFailure.invalid }
        }
    }
}
