import AidesCore
import Foundation
import Vapor

func registerResourceChoices(_ api: RoutesBuilder, service: AidesService) {
    api.post("resource-choices") { req in
        let device = try await service.authenticatedDevice(req)
        do {
            let reply = try await service.resourceChoice(decode(CJ.self, req), device: device)
            _ = try await service.authenticatedDevice(req)
            return try json(reply)
        } catch let error as Abort { throw error }
        catch { throw Abort(.conflict, reason: "Resource selection unavailable. Check access and choose again.") }
    }
}

extension AidesService {
    func resourceChoice(_ input: CJ, device: UUID) async throws -> CJ {
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        if ["list","available","status"].contains(input["op"]?.text ?? "") {
            var state = await store.snapshot()
            return try gateway.resourceChoice(input, device: device, state: &state)
        }
        return try await store.update { state in
            try gateway.resourceChoice(input, device: device, state: &state)
        }
    }
}

extension OperationGateway {
    func resourceChoice(_ input: CJ, device: UUID, state: inout ServerState) throws -> CJ {
        let scope = try policy.page(device, in: state)
        let action = try input.field("op")
        let target = input["target"]?.uuid ?? input["id"]?.uuid.flatMap { state.context.resourceChoices[$0]?.target }
        return try observed("resource.choice", scope: scope, target: target, key: TaskBasis.fingerprint(input)) {
            switch action {
            case "list":
                try input.fields("op", action)
                let remote = device != state.devices?.host
                if remote {
                    guard ChatProjection.projectEditEnabled, state.context.remoteEdits.available(device, state: state)
                    else { throw Abort(.forbidden) }
                } else { try ResourceChoice.host(device, in: state) }
                let choices = state.context.resourceChoices.values.filter {
                    $0.status == "pending" && $0.target == device && (!remote || $0.purpose == "projectEditFolder") &&
                        ($0.purpose != "projectEditFolder" || ChatProjection.projectEditEnabled) &&
                        (try? $0.check(state)) != nil
                }
                return .object(["items": .array(choices.sorted { $0.expires < $1.expires }.map(\.response))])
            case "available", "start":
                if input["purpose"] == .string("projectEditFolder"), !ChatProjection.projectEditEnabled {
                    throw Abort(.upgradeRequired)
                }
                var choice = try ResourceChoice(input, device: device, state: state)
                if action == "available" { return choice.available(in: state) }
                state.context.resourceChoices = state.context.resourceChoices.filter { $0.value.expires > .now }
                guard state.context.resourceChoices.count < 128,
                      state.context.resourceChoices.values.count(where: {
                          $0.requester == device && $0.status != "rejected" && $0.status != "cancelled"
                      }) < 16 else { throw Abort(.tooManyRequests) }
                if input["reuse"] != nil { try choice.select(nil, gateway: self, state: state) }
                state.context.resourceChoices[choice.id] = choice
                return choice.response
            case "select", "selectRemote", "reject", "cancel", "status":
                try input.fields(action == "select" ? "op id ticket" : action == "selectRemote" ? "op id name" : "op id", action)
                let id = try input.identifier("id")
                guard var choice = state.context.resourceChoices[id] else { throw Abort(.conflict) }
                if choice.purpose == "projectEditFolder", !ChatProjection.projectEditEnabled {
                    throw Abort(.upgradeRequired)
                }
                try choice.check(state)
                if action == "status" || action == "cancel" {
                    guard choice.requester == device else { throw Abort(.forbidden) }
                    if action == "status" { return choice.response }
                    guard ["pending","ready"].contains(choice.status) else { throw Abort(.conflict) }
                    choice.status = "cancelled"
                    choice.pin = nil
                    choice.remoteLeaf = nil
                    choice.projectGrant = nil
                } else {
                    guard choice.target == device, choice.status == "pending" else { throw Abort(.forbidden) }
                    if action == "reject" { choice.status = "rejected" }
                    else if action == "selectRemote" {
                        let name = try input.field("name")
                        guard choice.purpose == "projectEditFolder", choice.pin == nil, device != state.devices?.host,
                              let session = WorkspaceSession.current, session.device == device,
                              (try? ProjectRelativePath(name).components.count) == 1 else { throw Abort(.forbidden) }
                        try state.context.remoteEdits.selected(choice.id, session: session, state: state)
                        choice.remoteLeaf = name
                        choice.status = "ready"
                        choice.expires = min(choice.expires, .now + .seconds(ProjectEditChoice.lifetime))
                    } else {
                        // No network peer can read or consume a host-local handoff.
                        try ResourceChoice.host(device, in: state)
                        try choice.select(input.identifier("ticket"), gateway: self, state: state)
                    }
                }
                state.context.resourceChoices[id] = choice
                return choice.response
            default: throw Abort(.badRequest)
            }
        }
    }
}
