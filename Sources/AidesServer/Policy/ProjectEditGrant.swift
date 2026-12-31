import AidesCore
import Foundation

/// Server storage only. No migration from ProjectGrant: a script grant never
/// included permission to enumerate or edit a folder on behalf of a model.
struct ProjectEditGrant: Codable, Equatable, Sendable {
    let workspace: UUID
    let area: UUID
    let project: UUID
    let grantor: UUID
    let requester: UUID
    let root: ComponentFilePin
    let binding: ProjectEditBinding
}

extension ProjectEditGrant {
    var remoteSelection: UUID? {
        guard !root.root.isFileURL, let id = UUID(uuidString: root.root.path),
              root == .remoteSelection(id) else { return nil }
        return id
    }

    func validate(in state: ServerState, workspace directory: URL, online: Bool = true) throws {
        guard workspace == state.workspaceID, grantor == binding.target,
              binding.version == ProjectEditBinding.currentVersion,
              state.app.projects.contains(where: { $0.id == project && $0.areaID == area })
        else { throw ProjectIO.changed }
        try state.requireArea(area)
        if remoteSelection != nil {
            try state.requireRemoteEditor(grantor, online: online)
            try binding.access.validate()
            guard try ProjectRelativePath(binding.folder).components.count == 1 else { throw ProjectIO.changed }
            return
        }
        try ResourceChoice.host(grantor, in: state)
        try validateLocalRoot(workspace: directory)
    }

    /// Only called where the actual folder is held. Device identity and
    /// picker custody are checked separately by the authenticated receiver.
    func validateLocalRoot(workspace directory: URL) throws {
        guard grantor == binding.target, binding.version == ProjectEditBinding.currentVersion,
              root.root.isFileURL, root.name == nil, root.version == nil, root.size == 0,
              root.root.pathComponents.count > 2, root.root.path.utf8.count < 4096,
              root.root.lastPathComponent.utf8.elementsEqual(binding.folder.utf8) else {
            throw ProjectIO.changed
        }
        try binding.access.validate()
        _ = try ProjectRelativePath(binding.folder)
        // Neither the workspace itself, its descendants, nor a parent whose
        // recursive grant could reach the private recovery area is eligible.
        try ProjectEditScope.outsideWorkspace(root, workspace: directory)
        try ProjectEditScope.outsideWorkspace(.choose(directory, directory: true), workspace: root.root)
    }
}

extension ServerState {
    func requireRemoteEditor(_ target: UUID, online: Bool = true) throws {
        try requirePairedDevice(target)
        guard let board = devices, let host = board.host, host != target,
              tokenOwners.values.contains(target) else { throw ProjectIO.changed }
        // Project editing has its own native selection and revision. An
        // unrelated shared chat folder is neither required nor sufficient.
        guard let peer = board.uniqueProfile(target),
              peer.version == 1, peer.verifiedHost != true,
              !online || peer.online else { throw ProjectIO.changed }
        try ResourceChoice.host(host, in: self)
    }

    /// Called in the same store transaction as the authenticated, one-use
    /// folder selection. A downgrade or unbind never reuses the old revision.
    @discardableResult
    mutating func setProjectEditAccess(project: UUID, device: UUID, target: UUID, previous: UUID?,
                                       root: ComponentFilePin?, access: ProjectEditAccess?,
                                       workspace directory: URL, selectedLeaf: String? = nil) throws -> ProjectEditBinding? {
        let scope = try Policy().page(device, in: self)
        let old = editFolders?[project]
        guard let area = app.projects.first(where: { $0.id == project })?.areaID,
              old?.binding.revision == previous,
              old.map({ $0.project == project && $0.workspace == scope.workspace && $0.area == area }) ?? true
        else { throw ProjectIO.changed }
        try requireArea(area)
        let revision = UUID()
        let replacement: ProjectEditGrant?
        if let access {
            try access.validateForGrant()
            guard let chosen = root ?? old?.root,
                  root != nil || old?.grantor == target else { throw ProjectIO.changed }
            let folder: String
            if chosen.root.isFileURL {
                guard selectedLeaf == nil else { throw ProjectIO.changed }
                folder = chosen.root.lastPathComponent
            } else if root != nil, let selectedLeaf {
                folder = selectedLeaf
            } else {
                guard root == nil, let old, old.remoteSelection != nil, old.binding.access.permits(access)
                else { throw ProjectIO.changed }
                folder = old.binding.folder
            }
            let binding = ProjectEditBinding(revision: revision, target: target, folder: folder, access: access)
            let grant = ProjectEditGrant(workspace: scope.workspace, area: area, project: project,
                                         grantor: target, requester: device, root: chosen, binding: binding)
            try grant.validate(in: self, workspace: directory, online: root != nil)
            replacement = grant
        } else {
            // A lost directory or offline target must never block revocation.
            guard root == nil, old?.grantor == target else { throw ProjectIO.changed }
            replacement = nil
        }
        // The first grant and its minimum reader version land in one commit.
        // An old server would otherwise silently drop restrictions on save.
        schemaVersion = schemaVersion >= Self.componentSchema ? Self.componentEditSchema : Self.editSchema
        if editFolders == nil { editFolders = [:] }
        if editRevisions == nil { editRevisions = [:] }
        editFolders?[project] = replacement
        editRevisions?[project] = revision
        context.resourceChoices = context.resourceChoices.filter { _, choice in
            !["projectEdit", "projectEditFolder"].contains(choice.purpose) || choice.request["project"]?.uuid != project
        }
        return replacement?.binding
    }
}
