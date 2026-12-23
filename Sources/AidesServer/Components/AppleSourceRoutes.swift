import AidesCore
import Foundation
import Vapor

extension OperationGateway {
    /// Prompting can take longer than a client HTTP timeout. The initiating
    /// desktop polls with its own bearer, cancellation invalidates the lease.
    func appleSelection(_ input: CJ, device: UUID, service: AidesService) async throws -> CJ {
        let store = service.store
        let state = await store.snapshot()
        let principal = try policy.page(device, in: state)
        guard input["workspaceID"]?.uuid == principal.workspace else { throw Abort(.forbidden) }
        switch try input.field("action") {
        case "appleGrants":
            try input.fields("action workspaceID profiles", "appleGrants")
            let profiles = try input["profiles"].map { _ in
                try input.packageArray("profiles", "appleGrants", choices: Set(AppleRoute.all.map(\.profile)))
            }
            return try state.appleGrants(workspace: principal.workspace, device: device, profiles: profiles)
        case "appleSelect":
            try input.fields("action workspaceID revision generation scope target hostCapabilities", "appleSelect")
            let choice = try observed("apple.select", scope: principal, target: input["target"]?.uuid,
                                      key: TaskBasis.fingerprint(input)) {
                try AppleSourceChoice(input, from: device, in: state, registry: registry)
            }
            let call = choice.invocation
            try await store.update { current in
                try choice.check(current)
                current.context.appleChoices = current.context.appleChoices.filter {
                    $0.value.expires > .now && $0.value.revision == choice.revision
                }
                guard current.context.appleChoices.count < 64,
                      current.context.appleChoices.values.count(where: {
                          $0.invocation.origin == device && $0.result?.failure == nil
                      }) < 8 else { throw Abort(.tooManyRequests) }
                current.context.appleChoices[call.id] = choice
            }
            Task {
                let result: AppleResult
                do {
                    let value = try await AppleBroker.shared.execute(call, in: store, timeout: 180) { live in
                        guard live.context.appleChoices[call.id]?.invocation == call else { throw Abort(.conflict) }
                        try choice.check(live)
                    }
                    result = AppleResult(value: value)
                } catch {
                    result = AppleResult(failure: error as? AppleFailure ?? .unknown)
                }
                // Saving the reply cannot resurrect a cancelled request or a
                // grant from a previous installation, host or binding.
                try? await store.update { current in
                    try choice.check(current)
                    current.context.appleChoices[call.id]?.finish(result)
                }
            }
            return choice.response
        case "applePoll", "appleCancel":
            try input.fields("action workspaceID ticket", "appleSelection")
            let ticket = try input.identifier("ticket")
            guard let choice = state.context.appleChoices[ticket] else { throw Abort(.conflict) }
            guard choice.invocation.origin == device else { throw Abort(.forbidden) }
            if input["action"] == .string("appleCancel") {
                try await store.update { current in
                    guard try policy.page(device, in: current) == principal,
                          current.context.appleChoices[ticket]?.invocation == choice.invocation
                    else { throw Abort(.conflict) }
                    current.context.appleChoices[ticket] = nil
                }
                return .object([:])
            }
            try choice.check(state)
            return choice.response
        default: throw Abort(.badRequest)
        }
    }
}

extension ServerState {
    /// A retention inventory for the *owning* Mac only. Never used as execution
    /// authority. Keep an in-flight choice while the user reviews it, and keep
    /// temporarily unavailable roots (for example a paused Area).
    func appleGrants(workspace: UUID, device: UUID, profiles: [String]?) throws -> CJ {
        try requirePairedDevice(device)
        guard workspace == workspaceID else { throw Abort(.forbidden) }
        var rows = [CJ]()
        func retain(_ id: UUID, generation: UUID?, profile: String?, resource: String?) throws {
            guard let generation, let profile, let resource else { throw Abort(.conflict) }
            guard profiles?.contains(profile) != false else { return }
            rows.append(.object(["binding": .id(id), "generation": .id(generation),
                                 "profile": .string(profile), "resource": .string(resource)]))
        }
        for binding in bindings ?? [] {
            guard let source = components.settings[binding.id]?["apple"], source["device"]?.uuid == device else { continue }
            try retain(binding.id, generation: binding.generation, profile: source["profile"]?.stringValue,
                       resource: source["resource"]?.stringValue)
        }
        for choice in context.appleChoices.values where choice.invocation.target == device {
            guard let value = choice.result?.value, (try? choice.check(self)) != nil else { continue }
            try retain(choice.invocation.binding, generation: choice.invocation.generation,
                       profile: choice.invocation.profile, resource: value["resourceID"]?.stringValue)
        }
        return .object(["workspaceID": .id(workspace), "grants": .array(rows)])
    }
}
