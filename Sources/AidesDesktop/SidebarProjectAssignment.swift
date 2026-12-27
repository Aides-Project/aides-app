import AidesCore
import Foundation

/// An unassigned project and all its chats move together. Confirm only the
/// exact names, chat membership and workspace connection shown to the user.
struct SidebarProjectAssignment {
    let project: UUID
    let area: UUID
    let projectName: String
    let areaName: String
    private let chats: Set<UUID>
    private let session: ChatSession

    static func label(_ project: Project, in projects: [Project]) -> String {
        let duplicate = projects.contains { $0.id != project.id && $0.name == project.name }
        return duplicate ? "\(project.name) (\(project.id.uuidString.prefix(8)))" : project.name
    }

    @MainActor init?(project: Project, area: UUID, workspace: Workspace) {
        guard let session = ChatSession(workspace), project.areaID == nil,
              let owner = workspace.state.areas.first(where: { $0.id == area }),
              workspace.state.projects.contains(where: { $0.id == project.id && $0.areaID == nil && $0.name == project.name })
        else { return nil }
        self.project = project.id
        self.area = area
        self.session = session
        projectName = Self.label(project, in: workspace.state.projects)
        if workspace.state.areas.contains(where: { $0.id != area && $0.name == owner.name }) {
            areaName = "\(owner.name) (\(area.uuidString.prefix(8)))"
        } else { areaName = owner.name }
        chats = Set(workspace.state.chats.filter { $0.projectID == project.id }.map(\.id))
    }

    @MainActor func current(in workspace: Workspace) -> Bool {
        guard let row = workspace.state.projects.first(where: { $0.id == project }),
              let next = Self(project: row, area: area, workspace: workspace) else { return false }
        return session == next.session && areaName == next.areaName && projectName == next.projectName && chats == next.chats
    }
}
