import AidesCore
import SwiftUI

struct ChatSidebarArea {
    let name: String
    let projects: [Project]
    let legacyProjects: [Project]
    let workspace: Workspace
    let openSettings: () -> Void
    let newProject: () -> Void
    let adoptProject: (UUID) -> Void
}

struct AreaSidebar: View {
    let area: ChatSidebarArea
    let chats: [Chat]
    let selection: UUID?
    let canEdit: Bool
    let newChat: (UUID?) -> Void
    let archiveChat: (UUID) -> Void
    let openChat: (UUID) -> Void

    var body: some View {
        let chatsByProject = Dictionary(grouping: chats, by: \.projectID)
        ChatSidebarSection(title: L10n.text("Projects")) {
            ChatSidebarAction(title: L10n.text("New Project"), icon: "plus", action: area.newProject)
                .disabled(!canEdit)
            if !area.legacyProjects.isEmpty {
                Menu {
                    ForEach(area.legacyProjects) { project in
                        Button(project.name) { area.adoptProject(project.id) }
                    }
                } label: {
                    Label(L10n.text("Assign to This Area"), systemImage: "folder.badge.plus")
                        .desktopUIFont(.callout)
                }
                .padding(.horizontal, 8)
                .disabled(!canEdit)
                .accessibilityIdentifier("adopt-legacy-project")
            }
            ForEach(area.projects) { project in
                ProjectSidebarRow(
                    workspace: area.workspace, project: project,
                    chats: chatsByProject[project.id, default: []],
                    selection: selection,
                    canEdit: canEdit,
                    newChat: { newChat(project.id) },
                    archiveChat: archiveChat,
                    openChat: openChat
                )
            }
        }
    }
}

private struct ProjectSidebarRow: View {
    let workspace: Workspace
    let project: Project
    let chats: [Chat]
    let selection: UUID?
    let canEdit: Bool
    let newChat: () -> Void
    let archiveChat: (UUID) -> Void
    let openChat: (UUID) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var showsSettings = false
    @ViewState private var isExpanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            SidebarListRow(rowActions: .project(enabled: canEdit, settings: { showsSettings = true }, newChat: newChat),
                           labelHelp: project.name, action: toggleExpanded) {
                Label {
                    Text(project.name)
                } icon: {
                    Image(systemName: isExpanded ? "folder.badge.plus" : "folder.badge.minus")
                        .frame(width: 22)
                        .accessibilityHidden(true)
                }
            }
            .sheet(isPresented: $showsSettings) { ContextSettingsSheet(workspace: workspace, area: project.areaID, project: project.id) }
            .accessibilityValue(isExpanded ? L10n.text("Expanded") : L10n.text("Collapsed"))

            if isExpanded {
                ChatSidebarRows(
                    chats: chats, selection: selection, canArchive: canEdit, archiveChat: archiveChat, openChat: openChat
                )
                .padding(.leading, 22)
                .transition(.opacity)
            }
        }
    }

    private func toggleExpanded() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            isExpanded.toggle()
        }
    }
}
