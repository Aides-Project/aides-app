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
    let adoptProject: (SidebarProjectAssignment) -> Void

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

    @ViewState private var assignment: SidebarProjectAssignment?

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
                           addTitle: L10n.text("New Project"), empty: area.projects.isEmpty) {
            if !area.legacyProjects.isEmpty {
                DesktopActionMenu {
                    ForEach(area.legacyProjects) { project in
                        Button(SidebarName.project(project, in: area.workspace.state.projects)) {
                            assignment = SidebarProjectAssignment(project: project, area: area.id, workspace: area.workspace)
                        }
                    }
                } label: {
                    Label(L10n.text("Assign to This Area"), systemImage: "folder.badge.plus")
                        .desktopUIFont(.callout)
                }
                .controlSize(.small)
                .padding(.horizontal, 8)
                .disabled(!canEdit)
                .accessibilityIdentifier("adopt-legacy-project")
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(area.projects) { project in
                    ProjectSidebarRow(workspace: area.workspace, project: project,
                        title: SidebarName.project(project, in: area.projects), chats: chatsByProject[project.id, default: []],
                        selection: selection, canEdit: canEdit,
                        collapsed: area.$collapsedProjects,
                        newChat: { newChat(project.id) }, archiveChat: archiveChat, openChat: openChat)
                        .id(project.id)
                }
            }.scrollTargetLayout()
        }
        .alert(L10n.text("Assign to This Area"), isPresented: Binding(
            get: { assignment != nil }, set: { if !$0 { assignment = nil } }
        ), presenting: assignment) { request in
            Button(L10n.text("Assign to This Area")) { area.adoptProject(request) }
                .disabled(!canEdit || !request.current(in: area.workspace))
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { request in
            if request.current(in: area.workspace) {
                Text(L10n.text("Assign \(request.projectName) and its chats to \(request.areaName)?") + "\n\n" +
                     ccText("The Area’s instructions and component permissions will apply. You can’t move this project to another Area.",
                            "该领域的指令和组件权限将适用。分配后无法将项目改到其他领域。"))
            } else {
                Text(ccText("The project or workspace changed. Cancel and check again.", "项目或工作区已变化，请取消并重新核对。"))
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

/// Freeze the read target at presentation. A replacement connection must not
/// silently reopen the same project ID in a different workspace.
struct ProjectSidebarActivity: Hashable, Identifiable {
    let session: ChatSession
    let area: UUID
    let project: UUID
    var id: Self { self }

    @MainActor init?(workspace: Workspace, project: Project) {
        guard !workspace.isPreview, let session = ChatSession(workspace),
              let area = project.areaID, workspace.state.areas.contains(where: { $0.id == area }),
              workspace.state.projects.contains(where: { $0.id == project.id && $0.areaID == area })
        else { return nil }
        self.session = session
        self.area = area
        self.project = project.id
    }
}

struct ProjectSidebarRow: View {
    @Environment(\.desktopTypography) private var typography
    @Environment(\.displayScale) private var displayScale
    let workspace: Workspace
    let project: Project
    let title: String
    let chats: [Chat]
    let selection: UUID?
    let canEdit: Bool
    @Binding var collapsed: Set<UUID>
    let newChat: () -> Void
    let archiveChat: (UUID) -> Void
    let openChat: (UUID) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var showsSettings = false
    @ViewState private var presentedActivity: ProjectSidebarActivity?
    private var isExpanded: Bool { !collapsed.contains(project.id) }

    var body: some View {
        let activity = ProjectSidebarActivity(workspace: workspace, project: project)
        let actions = SidebarRowActions.project(
            enabled: canEdit, id: project.id, activityEnabled: activity != nil,
            activity: project.areaID == nil ? nil : {
                guard !showsSettings, let activity,
                      activity == ProjectSidebarActivity(workspace: workspace, project: project) else { return }
                presentedActivity = activity
            },
            settings: { showsSettings = true }, newChat: newChat
        )
        VStack(alignment: .leading, spacing: 3) {
            SidebarListRow(rowActions: actions, labelHelp: title, action: toggleExpanded) {
                Label {
                    Text(verbatim: title).truncationMode(.middle)
                } icon: {
                    Image(systemName: isExpanded ? "folder.badge.plus" : "folder.badge.minus")
                        .frame(width: typography.controlHeight(22))
                        .accessibilityHidden(true)
                }
                .accessibilityValue(isExpanded ? L10n.text("Expanded") : L10n.text("Collapsed"))
            }
            .sheet(isPresented: $showsSettings) {
                ContextSettingsSheet(workspace: workspace, area: project.areaID, project: project.id)
            }
            .sheet(item: $presentedActivity) { target in
                ProjectActivitySheet(workspace: workspace, session: target.session, area: target.area,
                                     project: target.project, openChat: openChat)
            }
            .onChange(of: activity) {
                if presentedActivity != activity { presentedActivity = nil }
            }
            .managementFocusRestore(coveredBy: showsSettings || presentedActivity != nil)
            if isExpanded {
                ChatSidebarRows(chats: chats, selection: selection, canArchive: canEdit,
                                archiveChat: archiveChat, openChat: openChat)
                    .padding(.leading, Self.chatIndent(typography: typography, displayScale: displayScale))
                    .transition(.opacity)
            }
        }
    }

    nonisolated static func chatIndent(typography: DesktopTypography, displayScale: CGFloat) -> CGFloat {
        let scale = max(1, displayScale)
        return (typography.controlHeight(22) * 0.5 * scale).rounded() / scale
    }

    private func toggleExpanded() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            if isExpanded { collapsed.insert(project.id) }
            else { collapsed.remove(project.id) }
        }
    }
}
