import AidesCore
import Foundation
import Vapor

func registerProjectOperations(_ api: RoutesBuilder, service: AidesService) {
    registerResourceChoices(api, service: service)
    registerProjectEditFolders(api, service: service)
    api.post("tasks", ":id", "commands") { req in
        let device = try await service.authenticatedDevice(req)
        let displays = try await service.commandDisplays(id(req), request: decode(CommandDisplayRequest.self, req), device: device)
        guard try await service.authenticatedDevice(req) == device else { throw Abort(.forbidden) }
        return try json(displays)
    }
    api.get("tasks", ":id", "operations") { req in
        let device = try await service.authenticatedDevice(req)
        let details = try await service.operationDetails(id(req), device: device,
            summaryOnly: req.query[String.self, at: "pending"] == "1",
            explicitReview: req.query[String.self, at: "review"] == "1",
            mapVersion: req.query[Int.self, at: "map"])
        _ = try await service.authenticatedDevice(req)
        return try json(details)
    }
    api.post("tasks", ":id", "operations", "decision") { req in
        let device = try await service.authenticatedDevice(req)
        return try await json(service.decide(id(req), input: decode(OperationDecision.self, req), device: device))
    }
    api.post("chats", ":id", "approval") { req in
        let device = try await service.authenticatedDevice(req)
        return try await json(service.setApproval(id(req), change: decode(ChangeApproval.self, req), device: device))
    }
    api.post("projects", ":id", "check-folder") { req in
        let device = try await service.authenticatedDevice(req)
        return try await json(service.setFolder(id(req), change: decode(BindingChange.self, req), device: device))
    }
}

extension AidesService {
    func setApproval(_ chat: UUID, change edit: ChangeApproval, device: UUID) async throws -> AppState {
        try await change(deviceID: device) { state in
            try state.requirePairedDevice(device)
            guard let index = state.app.chats.firstIndex(where: { $0.id == chat && $0.archivedAt == nil }),
                  state.app.chats[index].approval?.version == edit.previous else { throw Abort(.conflict) }
            guard edit.mode != .full || edit.confirmed else { throw Abort(.forbidden) }
            let follow = edit.followsProjectAccess == true
            if follow {
                guard ChatProjection.projectEditEnabled else { throw Abort(.upgradeRequired) }
                guard edit.mode == .ask, edit.confirmed, state.app.chats[index].projectID != nil else {
                    throw Abort(.forbidden)
                }
            }
            // Never clear the policy version. Returning to defaults must
            // invalidate pending permits, even those created before any choice.
            state.app.chats[index].approval = ApprovalSetting(edit.mode, followsProjectAccess: follow)
        }
    }

    func setFolder(_ project: UUID, change edit: BindingChange, device: UUID) async throws -> AppState {
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        return try await change(deviceID: device) { state in
            let scope = try gateway.policy.page(device, in: state)
            let replacement: ProjectGrant?
            let previous: UUID?
            switch (edit.ticket, edit.remove) {
            case (.some(let ticket), nil):
                if let choice = state.context.resourceChoices[ticket] {
                    guard choice.request["project"]?.uuid == project, let value = choice.projectGrant else {
                        throw Abort(.forbidden)
                    }
                    try gateway.observed("project.bind", scope: scope, target: choice.target, key: ticket.uuidString) {
                        _ = try choice.resolve("project", device: device, state: state)
                    }
                    (replacement, previous) = (value, choice.request["previous"]?.uuid)
                    state.context.resourceChoices[ticket] = nil
                } else {
                    do {
                        (replacement, previous) = try gateway.folder(ticket: ticket, project: project,
                                                                     device: device, state: state)
                    } catch { throw Abort(.forbidden, reason: "Choose a folder containing a regular check.sh file.") }
                }
            case (nil, .some(let old)):
                (replacement, previous) = (nil, old)
            default: throw Abort(.badRequest)
            }
            guard let area = state.app.projects.first(where: { $0.id == project })?.areaID,
                  state.checkFolders?[project]?.binding.id == previous,
                  replacement == nil || (replacement?.area == area && replacement?.workspace == state.workspaceID)
            else { throw Abort(.conflict) }
            if state.checkFolders == nil { state.checkFolders = [:] }
            state.checkFolders?[project] = replacement
        }
    }
}
