import AidesCore
import SwiftUI

struct ChatSidebarArea {
    let id: UUID
    let name: String
    let projects: [Project]
    let legacyProjects: [Project]
    let workspace: Workspace
    let pages: [AreaDestination]
    let current: WorkspacePage?
    let show: (WorkspacePage) -> Void
    let pending: Int
    @Binding var collapsedPages: Set<UUID>
    @Binding var collapsedProjects: Set<UUID>
    let openSettings: () -> Void
    let newProject: () -> Void
    let adoptProject: (UUID) -> Void

    @MainActor func activityButton() -> some View {
        SidebarListRow(selected: current == .activity, rowActions: nil,
                       labelHelp: L10n.text("Activity"), action: { show(.activity) }) {
            HStack {
                Label(L10n.text("Activity"), systemImage: "clock.arrow.circlepath")
                if pending > 0 {
                    Spacer(minLength: 4)
                    Text(pending, format: .number)
                        .desktopUIFont(.caption, weight: .semibold, monospacedDigit: true)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.orange.opacity(0.18), in: .capsule)
                        .accessibilityLabel(L10n.text("Pending · \(pending)"))
                }
            }
        }.accessibilityIdentifier("area-activity")
    }
}

struct AreaSidebar: View {
    let area: ChatSidebarArea
    let chats: [Chat]
    let selection: UUID?
    let canEdit: Bool
    let newChat: (UUID?) -> Void
    let archiveChat: (UUID) -> Void
    let openChat: (UUID) -> Void

    private var showsPages: Bool { !area.collapsedPages.contains(area.id) }

    var body: some View {
        let chatsByProject = Dictionary(grouping: chats, by: \.projectID)
        SidebarListRow(selected: area.current == .dashboard, rowActions: nil,
                       labelHelp: L10n.text("Dashboard"), action: { area.show(.dashboard) }) {
            Label(L10n.text("Dashboard"), systemImage: "square.grid.2x2")
        }.accessibilityIdentifier("area-dashboard-button")
        if !area.pages.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    if showsPages { area.collapsedPages.insert(area.id) }
                    else { area.collapsedPages.remove(area.id) }
                } label: {
                    HStack(spacing: 5) {
                        Text(L10n.text("Pages"))
                        Image(systemName: showsPages ? "chevron.down" : "chevron.right")
                            .desktopUIFont(.caption2, weight: .medium)
                    }
                    .desktopUIFont(.callout, weight: .medium)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8).frame(minHeight: 24)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityValue(L10n.text(showsPages ? "Expanded" : "Collapsed"))
                if showsPages {
                    ForEach(area.pages) { page in
                        SidebarListRow(selected: area.current == .component(page.id), rowActions: nil,
                                       labelHelp: page.source, action: { area.show(.component(page.id)) }) {
                            Label(page.name, systemImage: "rectangle.split.1x2")
                        }.accessibilityIdentifier("component-page-" + page.id)
                    }
                }
            }
        }
        ChatSidebarSection(title: L10n.text("Projects"), add: canEdit ? area.newProject : nil,
                           addTitle: L10n.text("New Project")) {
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
                ProjectSidebarRow(workspace: area.workspace, project: project,
                    chats: chatsByProject[project.id, default: []],
                    selection: selection, canEdit: canEdit,
                    collapsed: area.$collapsedProjects,
                    newChat: { newChat(project.id) }, archiveChat: archiveChat, openChat: openChat)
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
    @Binding var collapsed: Set<UUID>
    let newChat: () -> Void
    let archiveChat: (UUID) -> Void
    let openChat: (UUID) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.desktopTypography) private var typography
    @ViewState private var showsSettings = false
    private var isExpanded: Bool { !collapsed.contains(project.id) }
    private var chevronWidth: CGFloat { max(10, typography.uiSize - 3) }
    private var folderWidth: CGFloat { max(17, typography.uiSize * 1.3) }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            SidebarListRow(rowActions: .project(enabled: canEdit, settings: { showsSettings = true }, newChat: newChat),
                           labelHelp: project.name, action: toggleExpanded) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .desktopUIFont(.caption2, weight: .medium).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: chevronWidth).accessibilityHidden(true)
                    Image(systemName: "folder").frame(width: folderWidth).accessibilityHidden(true)
                    Text(project.name)
                }
            }
            .sheet(isPresented: $showsSettings) { ContextSettingsSheet(workspace: workspace, area: project.areaID, project: project.id) }
            .accessibilityValue(isExpanded ? L10n.text("Expanded") : L10n.text("Collapsed"))
            if isExpanded {
                ChatSidebarRows(chats: chats, selection: selection, canArchive: canEdit,
                                archiveChat: archiveChat, openChat: openChat)
                    .padding(.leading, chevronWidth + folderWidth + 12).transition(.opacity)
            }
        }
    }

    private func toggleExpanded() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            if isExpanded { collapsed.insert(project.id) }
            else { collapsed.remove(project.id) }
        }
    }
}
