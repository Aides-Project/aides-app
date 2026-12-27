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

    @MainActor func request(in workspace: Workspace, save: ProjectEditFolderChange? = nil) async throws -> ProjectEditFolderState {
        guard current(in: workspace), !Task.isCancelled else { throw CancellationError() }
        let client = try workspace.authenticated()
        let route = ["projects", project.uuidString, "edit-folder"]
        let result: ProjectEditFolderState
        if let save {
            try save.validate()
            guard save.area == area, save.remove || save.target == workspace.files.board.host else {
                throw ServerError.invalidResponse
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
    var mode: ProjectEditMode { didSet { if oldValue != mode { invalidate() } } }
    var recursive: Bool { didSet { if oldValue != recursive { invalidate() } } }
    var exclusions: String { didSet { if oldValue != exclusions { invalidate() } } }
    private(set) var selected: ReadyResource?
    private(set) var requiresSelection = false

    init(_ binding: ProjectEditBinding? = nil) {
        baseline = binding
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
        selected != nil || requiresSelection ||
        access != (baseline?.access ?? ProjectEditAccess(mode: .readOnly, recursive: false))
    }

    var valid: Bool { (try? access.validate()) != nil }

    mutating func invalidate() {
        if selected != nil { requiresSelection = true }
        selected = nil
    }

    func scope(host: UUID, project: UUID, area: UUID) -> ResourceScope {
        ResourceScope(target: host, project: project, area: area, previous: baseline?.revision, access: access)
    }

    mutating func choose(_ resource: ReadyResource, host: UUID?, project: UUID, area: UUID, requester: UUID) -> Bool {
        guard valid, let host, resource.requester == requester,
              scope(host: host, project: project, area: area) == resource.scope else { return false }
        selected = resource
        requiresSelection = false
        return true
    }

    /// A pending replacement never falls back to editing the original root.
    func change(in state: ProjectEditFolderState, host: UUID?, requester: UUID,
                remove: Bool = false) -> ProjectEditFolderChange? {
        guard state.binding == baseline else { return nil }
        if remove {
            guard let baseline else { return nil }
            return .init(area: state.area, target: baseline.target, previous: baseline.revision,
                         ticket: nil, access: nil, remove: true)
        }
        guard dirty, valid, let host, !requiresSelection else { return nil }
        if let selected {
            guard selected.requester == requester,
                  selected.scope == scope(host: host, project: state.project, area: state.area) else { return nil }
        } else {
            guard state.available, baseline?.target == host else { return nil }
        }
        return .init(area: state.area, target: host, previous: baseline?.revision,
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
