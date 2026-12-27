import AidesCore
import Foundation

enum SidebarName {
    static func project(_ project: Project, in projects: [Project]) -> String {
        distinguish(project.id, name: project.name, peers: projects.filter { $0.name == project.name }.map(\.id))
    }

    static func area(_ area: Area, in areas: [Area]) -> String {
        distinguish(area.id, name: area.name, peers: areas.filter { $0.name == area.name }.map(\.id))
    }

    private static func distinguish(_ id: UUID, name: String, peers: [UUID]) -> String {
        let others = peers.filter { $0 != id }
        guard !others.isEmpty else { return name }
        let short = id.uuidString.prefix(8)
        let code = others.contains { $0.uuidString.hasPrefix(short) } ? id.uuidString : String(short)
        return "\(name) (\(code))"
    }
}

/// An unassigned project and all its chats move together. Confirm only the
/// exact names, chat membership and workspace connection shown to the user.
struct SidebarProjectAssignment {
    let project: UUID
    let area: UUID
    let projectName: String
    let areaName: String
    private let chats: Set<UUID>
    private let session: ChatSession

    @MainActor init?(project: Project, area: UUID, workspace: Workspace) {
        guard let session = ChatSession(workspace), project.areaID == nil,
              let owner = workspace.state.areas.first(where: { $0.id == area }),
              workspace.state.projects.contains(where: { $0.id == project.id && $0.areaID == nil && $0.name == project.name })
        else { return nil }
        self.project = project.id
        self.area = area
        self.session = session
        projectName = SidebarName.project(project, in: workspace.state.projects)
        areaName = SidebarName.area(owner, in: workspace.state.areas)
        chats = Set(workspace.state.chats.filter { $0.projectID == project.id }.map(\.id))
    }

    @MainActor func current(in workspace: Workspace) -> Bool {
        guard let row = workspace.state.projects.first(where: { $0.id == project }),
              let next = Self(project: row, area: area, workspace: workspace) else { return false }
        return session == next.session && areaName == next.areaName && projectName == next.projectName && chats == next.chats
    }
}
