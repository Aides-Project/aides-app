import AidesCore
import Foundation
import Vapor

func registerProjectEditFolders(_ api: RoutesBuilder, service: AidesService) {
    registerRemoteProjectEdits(api, service: service)
    api.get("projects", ":id", "edit-folder") { req in
        let device = try await service.authenticatedDevice(req)
        guard ChatProjection.projectEditEnabled else { throw Abort(.upgradeRequired) }
        return try await json(service.projectEditFolder(id(req), device: device))
    }
    api.on(.POST, "projects", ":id", "edit-folder", body: .collect(maxSize: "32kb")) { req in
        let device = try await service.authenticatedDevice(req)
        guard ChatProjection.projectEditEnabled else { throw Abort(.upgradeRequired) }
        let change = try decode(ProjectEditFolderChange.self, req)
        guard let bytes = req.body.data,
              let raw = try? ComponentJSONDocument.decode(Data(bytes.readableBytesView), path: "edit-folder"),
              let keys = raw.objectValue?.keys,
              Set(keys).isSubset(of: ["area", "target", "previous", "ticket", "access", "remove"]),
              try raw["access"] == change.access.map({ try CJ.encoding($0) })
        else { throw Abort(.badRequest) }
        return try await json(service.setProjectEditFolder(id(req), change: change, device: device))
    }
}

extension AidesService {
    func projectEditFolder(_ project: UUID, device: UUID) async throws -> ProjectEditFolderState {
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        return try gateway.editFolder(project, device: device, state: await store.snapshot())
    }

    func setProjectEditFolder(_ project: UUID, change: ProjectEditFolderChange,
                              device: UUID) async throws -> ProjectEditFolderState {
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        return try await store.update { state in
            try gateway.changeEditFolder(project, change: change, device: device, state: &state)
        }
    }
}

extension OperationGateway {
    /// A missing resource is still removable. Never send the private grant to
    /// the settings window or mistake inability to stat it for a revoked grant.
    func editFolder(_ project: UUID, device: UUID, state: ServerState) throws -> ProjectEditFolderState {
        let scope = try policy.page(device, in: state)
        guard let area = state.app.projects.first(where: { $0.id == project })?.areaID
        else { throw Abort(.notFound) }
        try state.requireArea(area)
        let grant = state.editFolders?[project]
        if let grant {
            guard grant.project == project, grant.area == area, grant.workspace == scope.workspace
            else { throw Abort(.conflict) }
        }
        let available = grant.map { grant in
            if let selection = grant.remoteSelection,
               !state.context.remoteEdits.available(grant.grantor, selection: selection, state: state) { return false }
            return (try? policy.editGrant(project: project, device: device, state: state, workspace: registry.workspace,
                                   revision: grant.binding.revision)) != nil
        } ?? false
        return .init(project: project, area: area, binding: grant?.binding, available: available)
    }

    func changeEditFolder(_ project: UUID, change: ProjectEditFolderChange, device: UUID,
                          state: inout ServerState) throws -> ProjectEditFolderState {
        var scope = try policy.page(device, in: state)
        guard (try? change.validate()) != nil else { throw Abort(.badRequest) }
        guard state.app.projects.contains(where: { $0.id == project && $0.areaID == change.area }),
              state.editFolders?[project]?.binding.revision == change.previous else { throw Abort(.conflict) }
        scope.project = project
        scope.area = change.area
        return try observed("project.edit.access", scope: scope, target: change.target,
                            key: TaskBasis.fingerprint(change)) {
            let root: ComponentFilePin?
            var selectedLeaf: String?
            if let ticket = change.ticket {
                guard let choice = state.context.resourceChoices[ticket],
                      choice.purpose == "projectEditFolder", choice.requester == device,
                      choice.target == change.target, choice.area == change.area,
                      choice.request["project"]?.uuid == project, choice.request["previous"]?.uuid == change.previous,
                      try ProjectEditAccess.selection(choice.request["access"]) == change.access
                else { throw Abort(.forbidden) }
                do {
                    if let name = choice.remoteLeaf {
                        try choice.check(state)
                        guard choice.status == "ready", choice.pin == nil, change.target != state.devices?.host,
                              state.context.remoteEdits.available(change.target, selection: ticket, state: state)
                        else { throw Abort(.conflict) }
                        selectedLeaf = name
                        root = .remoteSelection(ticket)
                    } else {
                        root = try choice.resolve("projectEditFolder", device: device, state: state)
                    }
                }
                catch let error as Abort { throw error }
                catch { throw Abort(.conflict, reason: "The selected folder changed. Choose it again.") }
            } else {
                guard let grant = state.editFolders?[project], grant.grantor == change.target
                else { throw Abort(.conflict) }
                root = nil
            }
            do {
                // Changing the revision consumes all open picker tickets for
                // this project, including concurrent requests from peers.
                try state.setProjectEditAccess(project: project, device: device, target: change.target,
                                                previous: change.previous, root: root, access: change.access,
                                                workspace: registry.workspace, selectedLeaf: selectedLeaf)
            } catch let error as Abort { throw error }
            catch { throw Abort(.conflict, reason: "Check the project folder and its permissions.") }
            state.revise()
            return try editFolder(project, device: device, state: state)
        }
    }
}
