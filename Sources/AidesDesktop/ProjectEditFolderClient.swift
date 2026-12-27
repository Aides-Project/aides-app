import AidesCore
import Foundation

/// A chat shortcut can only open the same settings as the project. No reply,
/// command or model-supplied path can preselect a folder or a permission.
struct ProjectEditFolderContext: Equatable, Identifiable {
    let id = UUID()
    let session: ChatSession
    let workspaceID: UUID?
    let project: UUID
    let area: UUID
    let chat: UUID?
    let requester: UUID

    @MainActor init?(_ workspace: Workspace, project: UUID, area: UUID, chat: UUID? = nil) {
        guard !workspace.isPreview, let session = ChatSession(workspace), let requester = session.device else { return nil }
        self.session = session
        self.requester = requester
        self.workspaceID = workspace.currentWorkspaceID
        self.project = project
        self.area = area
        self.chat = chat
        guard current(in: workspace) else { return nil }
    }

    @MainActor func current(in workspace: Workspace) -> Bool {
        session == ChatSession(workspace) && workspaceID == workspace.currentWorkspaceID &&
        workspace.state.projects.contains { $0.id == project && $0.areaID == area } &&
        workspace.state.areas.contains { $0.id == area } &&
        (chat == nil || workspace.state.chats.contains {
            $0.id == chat && $0.areaID == area && $0.projectID == project && $0.archivedAt == nil
        })
    }

    @MainActor func remoteDevices(in workspace: Workspace) async throws -> Set<UUID> {
        guard current(in: workspace), !Task.isCancelled else { throw CancellationError() }
        let client = try workspace.authenticated()
        let ids: [UUID] = try await client.get(["project-edit-devices"])
        guard current(in: workspace), !Task.isCancelled else { throw CancellationError() }
        let candidates = Set(ids)
        guard candidates.count == ids.count, !ids.contains(where: { $0 == workspace.files.board.host })
        else { throw ServerError.invalidResponse }
        return candidates.intersection(workspace.state.devices.map(\.id))
    }

    @MainActor func request(in workspace: Workspace, save: ProjectEditFolderChange? = nil) async throws -> ProjectEditFolderState {
        guard current(in: workspace), !Task.isCancelled else { throw CancellationError() }
        let client = try workspace.authenticated()
        let route = ["projects", project.uuidString, "edit-folder"]
        let result: ProjectEditFolderState
        if let save {
            try save.validate()
            guard save.area == area else { throw ServerError.invalidResponse }
            // A remote choice must still be on the exact device that issued
            // the ticket. Downgrades and revocations also work while offline.
            if save.ticket != nil, save.target != workspace.files.board.host {
                guard try await remoteDevices(in: workspace).contains(save.target)
                else { throw ServerError.response(status: 409, message: "") }
            }
            result = try await client.post(route, body: save)
        } else {
            result = try await client.get(route)
        }
        guard current(in: workspace), !Task.isCancelled else { throw CancellationError() }
        try ProjectEditFolderDraft.check(result, project: project, area: area, change: save)
        return result
    }
}

struct ProjectEditFolderDraft {
    let baseline: ProjectEditBinding?
    var target: UUID? { didSet { if oldValue != target { invalidate() } } }
    var mode: ProjectEditMode { didSet { if oldValue != mode { invalidate() } } }
    var recursive: Bool { didSet { if oldValue != recursive { invalidate() } } }
    var exclusions: String { didSet { if oldValue != exclusions { invalidate() } } }
    private(set) var selected: ReadyResource?
    private(set) var requiresSelection = false

    init(_ binding: ProjectEditBinding? = nil) {
        baseline = binding
        target = binding?.target
        mode = binding?.access.mode ?? .readOnly
        recursive = binding?.access.recursive ?? false
        exclusions = binding?.access.exclusions.joined(separator: "\n") ?? ""
    }

    var access: ProjectEditAccess {
        // Preserve a restricted operation set when changing an existing mode.
        let prior = baseline?.access.operations ?? []
        return ProjectEditAccess(mode: mode, recursive: recursive,
            exclusions: exclusions.split(whereSeparator: \.isNewline).map(String.init),
            operations: prior.isEmpty ? ProjectEditKind.allCases : prior)
    }

    var dirty: Bool {
        selected != nil || requiresSelection || target != baseline?.target ||
        access != (baseline?.access ?? ProjectEditAccess(mode: .readOnly, recursive: false))
    }

    var valid: Bool { (try? access.validateForGrant()) != nil }

    var needsReversibleGrant: Bool {
        guard mode != .readOnly, let prior = baseline?.access else { return false }
        return (try? prior.validateForGrant()) == nil
    }

    var pathsValid: Bool { (try? access.validate()) != nil }

    mutating func invalidate() {
        if selected != nil { requiresSelection = true }
        selected = nil
    }

    func scope(host: UUID, project: UUID, area: UUID) -> ResourceScope {
        ResourceScope(target: target ?? host, project: project, area: area, previous: baseline?.revision, access: access)
    }

    mutating func choose(_ resource: ReadyResource, host: UUID?, project: UUID, area: UUID, requester: UUID,
                         remoteDevices: Set<UUID> = []) -> Bool {
        guard valid, let host, resource.requester == requester,
              resource.scope.target == host || remoteDevices.contains(resource.scope.target),
              scope(host: host, project: project, area: area) == resource.scope else { return false }
        selected = resource
        requiresSelection = false
        return true
    }

    func needsPicker(host: UUID?) -> Bool {
        if selected != nil { return false }
        guard !requiresSelection, let baseline, baseline.target == target else { return true }
        return target != host && !baseline.access.permits(access)
    }

    /// A pending replacement never falls back to editing the original root.
    func change(in state: ProjectEditFolderState, host: UUID?, requester: UUID,
                remove: Bool = false, remoteDevices: Set<UUID> = []) -> ProjectEditFolderChange? {
        guard state.binding == baseline else { return nil }
        if remove {
            guard let baseline else { return nil }
            return .init(area: state.area, target: baseline.target, previous: baseline.revision,
                         ticket: nil, access: nil, remove: true)
        }
        guard dirty, valid, !needsPicker(host: host), let target = target ?? host else { return nil }
        if let selected {
            guard let host, selected.requester == requester,
                  target == host || remoteDevices.contains(target),
                  selected.scope == scope(host: host, project: state.project, area: state.area) else { return nil }
        } else {
            guard let baseline, baseline.target == target, baseline.access != access,
                  target == host ? state.available : baseline.access.permits(access) else { return nil }
        }
        return .init(area: state.area, target: target, previous: baseline?.revision,
                     ticket: selected?.id, access: access)
    }

    static func check(_ state: ProjectEditFolderState, project: UUID, area: UUID,
                      change: ProjectEditFolderChange?) throws {
        guard state.project == project, state.area == area else { throw ServerError.invalidResponse }
        if let binding = state.binding {
            guard binding.version == ProjectEditBinding.currentVersion, FileAction.leaf(binding.folder),
                  (try? binding.access.validate()) != nil else { throw ServerError.invalidResponse }
        } else if state.available {
            throw ServerError.invalidResponse
        }
        if let change {
            guard change.area == area, change.remove == (state.binding == nil),
                  change.remove || (state.binding?.target == change.target &&
                     state.binding?.revision != change.previous && state.binding?.access == change.access)
            else { throw ServerError.invalidResponse }
        }
    }
}
