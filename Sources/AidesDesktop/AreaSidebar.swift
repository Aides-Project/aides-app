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
    let openPage: (AreaDestination) -> Void
    let managePage: (AreaDestination) -> Void
    let activity: SidebarActivity
    @Binding var collapsedPages: Set<UUID>
    @Binding var collapsedProjects: Set<UUID>
    let openSettings: () -> Void
    let newProject: () -> Void
    let adoptProject: (UUID) -> Void

    @MainActor func activityButton(palette: DesktopPalette) -> some View {
        SidebarListRow(selected: current == .activity, rowActions: nil,
                       labelHelp: L10n.text("Activity"), action: { show(.activity) }) {
            HStack {
                Label(L10n.text("Activity"), systemImage: "clock.arrow.circlepath")
                Spacer(minLength: 4)
                if activity.inProgress {
                    Image(systemName: "clock")
                        .desktopUIFont(.caption)
                        .foregroundStyle(palette.secondary.color)
                        .accessibilityLabel(ccText("In progress", "进行中"))
                        .help(ccText("In progress", "进行中"))
                }
                if activity.pending > 0 {
                    Text(activity.pending, format: .number)
                        .desktopUIFont(.caption, weight: .semibold, monospacedDigit: true)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(palette.warning)
                        .background(palette.surface.color, in: .capsule)
                        .accessibilityLabel(ccText("\(activity.pending) pending", "\(activity.pending) 项待处理"))
                        .help(ccText("Needs attention", "待处理"))
                }
            }
        }.accessibilityIdentifier("area-activity")
    }
}

struct AreaSidebar: View {
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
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
                    .foregroundStyle(palette.secondary.color)
                    .padding(.horizontal, 8).frame(minHeight: typography.controlHeight(24))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityValue(L10n.text(showsPages ? "Expanded" : "Collapsed"))
                if showsPages {
                    ForEach(area.pages) { page in
                        VStack(alignment: .leading, spacing: 4) {
                            pageRow(page)
                        }.id(page.installation)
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

    @ViewBuilder private func pageRow(_ page: AreaDestination) -> some View {
        let selected = area.current == .component(page.id)
        let show = { area.openPage(page) }
        let manage = { area.managePage(page) }
        let shortcut = page.installation == nil ? nil :
            SidebarPageShortcut(title: AreaFeatureShortcut.title, show: show, manage: manage)
        SidebarListRow(selected: selected, rowActions: nil, labelHelp: page.source, action: show, shortcut: shortcut) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: page.title)
                    if let qualifier = page.qualifier {
                        Text(verbatim: qualifier)
                            .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
                            .lineLimit(2).truncationMode(.middle)
                    }
                }
            } icon: {
                Image(systemName: "rectangle.split.1x2")
            }
        }.accessibilityIdentifier("component-page-" + page.id)
        if selected, shortcut != nil {
            Button(AreaFeatureShortcut.title, action: manage)
                .desktopLink()
                .desktopUIFont(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 8)
                .accessibilityIdentifier("component-page-manage-" + page.id)
        }
    }
}

private struct ProjectSidebarRow: View {
    @Environment(\.desktopTypography) private var typography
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
    @ViewState private var showsSettings = false
    @ViewState private var activitySession: ChatSession?
    private var isExpanded: Bool { !collapsed.contains(project.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            SidebarListRow(rowActions: .project(enabled: canEdit, settings: { showsSettings = true }, newChat: newChat),
                           labelHelp: project.name, action: toggleExpanded) {
                Label {
                    Text(project.name)
                } icon: {
                    Image(systemName: isExpanded ? "folder.badge.plus" : "folder.badge.minus")
                        .frame(width: typography.controlHeight(22))
                        .accessibilityHidden(true)
                }
            }
            .sheet(isPresented: $showsSettings) {
                ContextSettingsSheet(workspace: workspace, area: project.areaID, project: project.id)
            }
            .managementFocusRestore(coveredBy: showsSettings)
            .accessibilityIdentifier("project-settings-row-" + project.id.uuidString)
            .accessibilityValue(isExpanded ? L10n.text("Expanded") : L10n.text("Collapsed"))
            if isExpanded {
                if let area = project.areaID {
                    SidebarListRow(rowActions: nil, labelHelp: L10n.text("Project activity"),
                                   action: { activitySession = ChatSession(workspace) }) {
                        Label(L10n.text("Activity"), systemImage: "clock.arrow.circlepath")
                    }
                    .disabled(ChatSession(workspace) == nil || workspace.isPreview)
                    .accessibilityIdentifier("project-activity-" + project.id.uuidString)
                    .padding(.leading, typography.controlHeight(22))
                    .sheet(item: $activitySession) { session in
                        ProjectActivitySheet(workspace: workspace, session: session, area: area,
                                             project: project.id, openChat: openChat)
                    }
                }
                ChatSidebarRows(chats: chats, selection: selection, canArchive: canEdit,
                                archiveChat: archiveChat, openChat: openChat)
                    .padding(.leading, typography.controlHeight(22))
                    .transition(.opacity)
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
