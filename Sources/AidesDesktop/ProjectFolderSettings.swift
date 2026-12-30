import AidesCore
import SwiftUI

extension ProjectPlatform {
    var pickerLabel: String {
        switch self {
        case .untrustedMac: ccText("Inspect only", "仅查看")
        case .trustedMac: ccText("Isolated macOS process", "macOS 隔离进程")
        case .linux: ccText("Linux virtual machine", "Linux 虚拟机")
        }
    }

    var label: LocalizedText {
        switch self {
        case .untrustedMac: "Inspect only (execution blocked)"
        case .trustedMac: "Run a trusted macOS script in an isolated process"
        case .linux: "Run a Linux script in an isolated virtual machine"
        }
    }
}

struct LinuxPreparationNote: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.text("Only a copy of check.sh runs in an offline Linux guest. The project folder is never mounted."))
            Text(L10n.text("Running check.sh in Linux requires an Apple silicon server Mac with macOS 26 or later and the optional Linux support package."))
            Text(L10n.text("Initial setup requires approval to download about 359.2 MB. Aides never downloads this automatically or falls back to the macOS shell."))
            DisclosureGroup(L10n.text("Prepare a build with Linux support")) {
                Text(L10n.text("Run the preparation script from the source folder. Include the verified assets and signed helper when packaging Aides."))
                Text(verbatim: "scripts/macos/prepare-linux-vm.py --approve-download <NEW_DIRECTORY>")
                    .desktopCodeFont().textSelection(.enabled)
            }
        }
        .desktopUIFont(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct ProjectNeedsArea: View {
    let workspace: Workspace
    let projectID: UUID
    @ViewState private var destination: SidebarProjectAssignment?
    @ViewState private var creating = false
    @ViewState private var created: SidebarProjectAssignment?
    @ViewState private var submitting = false

    private var unassigned: Project? {
        workspace.state.projects.first { $0.id == projectID && $0.areaID == nil }
    }

    private var busy: Bool { submitting || workspace.isWorking || ChatSession(workspace) == nil }

    var body: some View {
        ScrollView {
            if let project = unassigned {
                ContentUnavailableView {
                    Label(L10n.text("Choose an Area for this project"), systemImage: "folder.badge.questionmark")
                } description: {
                    Text(verbatim: SidebarName.project(project, in: workspace.state.projects))
                } actions: {
                    if workspace.state.areas.isEmpty {
                        Button(L10n.text("New Area")) { creating = true }
                            .buttonStyle(.desktopFlatProminent)
                            .disabled(busy)
                            .accessibilityIdentifier("project-new-area")
                    } else {
                        let areas = workspace.state.areas.sorted { $0.sortOrder < $1.sortOrder }
                        DesktopPicker(L10n.text("Choose an Area"), selection: Binding(
                            get: { destination?.area },
                            set: { id in
                                guard let id, !busy else { return }
                                destination = SidebarProjectAssignment(project: project, area: id, workspace: workspace)
                            }
                        ), options: areas.map {
                            DesktopOption(Optional($0.id), SidebarName.area($0, in: areas), systemImage: $0.icon.displaySymbol)
                        }, showsLabel: false)
                        .disabled(busy)
                    }
                    if let error = workspace.error { Text(L10n.error(error)).foregroundStyle(DesktopWarning()) }
                }
            } else {
                ContentUnavailableView(L10n.text("Unavailable"), systemImage: "folder.badge.questionmark")
            }
        }
        .preference(key: SettingsBusyKey.self, value: submitting || destination != nil || creating)
        .onChange(of: ChatSession(workspace)) { destination = nil; created = nil; creating = false }
        .sheet(isPresented: $creating, onDismiss: {
            defer { created = nil }
            if let created, created.current(in: workspace) { destination = created }
        }) {
            NewAreaSheet(workspace: workspace) { id in
                guard let project = unassigned else { return }
                created = SidebarProjectAssignment(project: project, area: id, workspace: workspace)
            }
        }
        .alert(L10n.text("Assign to This Area"), isPresented: Binding(
            get: { destination != nil }, set: { if !$0 { destination = nil } }), presenting: destination) { request in
            Button(L10n.text("Assign to This Area")) {
                guard !busy, request.project == projectID, request.current(in: workspace) else { return }
                submitting = true
                Task {
                    defer { submitting = false }
                    guard !workspace.isWorking, request.current(in: workspace) else { return }
                    await workspace.adoptProject(request.project, into: request.area)
                }
            }
            .disabled(busy || !request.current(in: workspace))
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { request in
            if request.current(in: workspace) {
                Text(L10n.text("Assign \(request.projectName) and its chats to \(request.areaName)?") + "\n\n" +
                     ccText("The Area’s instructions and component permissions will apply. You can’t move this project to another Area.",
                            "该领域的指令和组件权限将适用。分配后无法将项目改到其他领域。"))
            } else {
                Text(ccText("The project or workspace changed. Cancel and check again.", "项目或工作区已变化，请取消并重新核对。"))
            }
        }
    }
}

struct ProjectFolderSettings: View {
    let workspace: Workspace
    let projectID: UUID

    var body: some View {
        if let project = workspace.state.projects.first(where: { $0.id == projectID }),
           let area = project.areaID, workspace.state.areas.contains(where: { $0.id == area }) {
            ProjectFolderForm(workspace: workspace, project: project, areaID: area,
                              draft: ProjectCheckDraft(previous: project.checkBinding?.id))
                .id(project.id).id(area).id(ChatSession(workspace))
        } else {
            ProjectNeedsArea(workspace: workspace, projectID: projectID)
        }
    }
}

/// Bind a choice to the folder access the user saw. Never silently replace
/// a newer check binding after a picker, a remote request or a peer's edit.
struct ProjectCheckDraft {
    var previous: UUID?
    var folder: URL?
    var selected: ReadyResource?
    var platform = ProjectPlatform.untrustedMac
    var trusted = false
    var canReport = false
    var needsNewSelection = false

    var dirty: Bool { folder != nil || selected != nil || platform != .untrustedMac || trusted || canReport }
    var permitsSelection: Bool {
        (platform != .trustedMac || trusted) && (platform != .untrustedMac || !canReport)
    }

    mutating func changePlatform(_ next: ProjectPlatform) {
        guard platform != next else { return }
        platform = next
        invalidateSelection()
        canReport = false
        trusted = false
    }

    mutating func report(_ next: Bool) {
        canReport = next && platform != .untrustedMac
        trusted = false
        invalidateSelection()
    }

    private mutating func invalidateSelection() {
        if selected != nil { needsNewSelection = true }
        selected = nil
    }

    mutating func choose(_ resource: ReadyResource) {
        trusted = false
        selected = resource
        needsNewSelection = false
    }

    mutating func choose(_ url: URL) {
        self = ProjectCheckDraft(previous: previous, folder: url)
    }

    mutating func receive(_ next: UUID?) {
        if !dirty { previous = next }
    }
}

/// Never let an open confirmation drift to another project, grant or host.
struct ProjectFolderRemoval: Equatable {
    let projectID: UUID
    let areaID: UUID
    let binding: CheckBinding
    let projectName: String
    let areaName: String
    let host: UUID?
    let hostName: String
    let session: ChatSession

    @MainActor init?(_ project: UUID, in workspace: Workspace) {
        guard let session = ChatSession(workspace),
              let current = workspace.state.projects.first(where: { $0.id == project }),
              let owner = workspace.state.areas.first(where: { $0.id == current.areaID }),
              let access = current.checkBinding else { return nil }
        projectID = project
        areaID = owner.id
        binding = access
        self.session = session
        projectName = SidebarName.project(current, in: workspace.state.projects)
        areaName = SidebarName.area(owner, in: workspace.state.areas)
        host = workspace.isLocalMode ? workspace.deviceID : workspace.files.board.host
        hostName = workspace.deviceLabel(host)
    }

    @MainActor func current(in workspace: Workspace) -> Bool {
        Self(projectID, in: workspace) == self
    }
}

private struct ProjectFolderForm: View {
    let workspace: Workspace
    let project: Project
    let areaID: UUID
    @ViewState var draft: ProjectCheckDraft
    @ViewState private var owner = WorkspacePresentation()
    @ViewState private var removing: ProjectFolderRemoval?
    @ViewState private var replacing = false
    @ViewState private var working = false
    @ViewState private var choosing = false
    private var binding: CheckBinding? { project.checkBinding }
    private var conflict: Bool { draft.previous != binding?.id }
    private var online: Bool { ChatSession(workspace) != nil && !workspace.isWorking && !workspace.isPreview }
    private var matches: Bool {
        workspace.state.projects.contains {
            $0.id == project.id && $0.areaID == areaID && $0.checkBinding?.id == draft.previous
        }
    }

    private func scope(_ host: UUID) -> ResourceScope {
        ResourceScope(target: host, project: project.id, area: areaID, previous: draft.previous,
                      platform: draft.platform, canReport: draft.canReport)
    }

    private var ready: Bool {
        if workspace.isLocalMode { return draft.folder != nil }
        guard let selected = draft.selected, let host = workspace.files.board.host else { return false }
        return selected.requester == workspace.deviceID && selected.scope == scope(host)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    ProjectEditFolderEntry(workspace: workspace, project: project.id, area: areaID)
                } header: { DesktopSectionHeader(SidebarName.project(project, in: workspace.state.projects)) }
                Section {
                    if workspace.isLocalMode {
                        SettingsDetail(L10n.text("Resource device"), value: workspace.deviceLabel(workspace.deviceID))
                    } else {
                        ResourceDevices(workspace: workspace, requester: workspace.deviceID)
                    }
                    if let binding {
                        currentAccess(binding)
                    } else if !draft.dirty {
                        Text(ccText("No check folder selected.", "尚未选择检查文件夹。")).foregroundStyle(DesktopSecondary())
                    }
                } header: { DesktopSectionHeader(L10n.text("Project checks")) }
                if !workspace.isPreview {
                    if conflict {
                        Text(L10n.text("Folder access changed elsewhere. Review the new access and choose the folder again."))
                            .foregroundStyle(DesktopWarning())
                    } else if ChatSession(workspace) == nil {
                        Text(ccText("Reconnect to review folder access.", "请重新连接工作区后核对文件夹权限。"))
                            .foregroundStyle(DesktopWarning())
                    }
                    if binding == nil || replacing || draft.dirty {
                        options.disabled(conflict || !online)
                    }
                }
                if let error = workspace.error { Text(L10n.error(error)).foregroundStyle(DesktopWarning()) }
            }
            .formStyle(.desktopSettings)
            if draft.dirty || replacing {
                Divider()
                SettingsActions(alignment: .trailing) {
                    Button(L10n.text("Cancel")) {
                        draft = ProjectCheckDraft(previous: binding?.id)
                        replacing = false
                    }
                    .buttonStyle(.desktopFlat).desktopUIFont(.body)
                    Button(binding == nil ? L10n.text("Use this folder") : ccText("Replace folder access", "替换文件夹权限"), action: save)
                        .buttonStyle(.desktopFlatProminent)
                        .disabled(!ready || !draft.permitsSelection || conflict || !online)
                }.padding(14)
            }
        }
        .background { WorkspaceWindowAnchor(owner: owner).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("context-project-checks")
        .disabled(working || choosing)
        .preference(key: SettingsDraftKey.self, value: draft.dirty)
        .preference(key: SettingsBusyKey.self, value: working || choosing || removing != nil)
        .onChange(of: binding?.id) { draft.receive(binding?.id) }
        .onChange(of: draft.selected) { old, _ in workspace.discardResource(old) }
        .onDisappear { workspace.discardResource(draft.selected) }
        .alert(L10n.text("Remove folder access?"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { request in
            Button(L10n.text("Remove folder access"), role: .destructive) {
                guard online, !working, matches, request.projectID == project.id,
                      request.binding.id == draft.previous, request.current(in: workspace) else { return }
                working = true
                Task {
                    defer { working = false }
                    guard matches, request.current(in: workspace) else { return }
                    await workspace.removeCheckFolder(request.binding.id, project: request.projectID)
                }
            }
            .disabled(!online || !request.current(in: workspace))
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { request in
            if request.current(in: workspace) {
                Text(verbatim: [request.projectName, request.areaName, request.hostName,
                                L10n.text("Checks will lose access to this folder. Files and reports are kept.")]
                    .joined(separator: "\n"))
            } else {
                Text(L10n.text("Folder access changed elsewhere. Review the new access and choose the folder again."))
            }
        }
    }

    private func currentAccess(_ binding: CheckBinding) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsDetail(ccText("Current access", "当前权限"), value: L10n.text(binding.platform.label))
            SettingsDetail(ccText("Markdown reports", "Markdown 报告"), value: binding.canReport
                ? ccText("Create new files only", "仅允许新建文件") : ccText("Not allowed", "不允许"))
            if binding.platform == .linux && !replacing { LinuxPreparationNote() }
            if !workspace.isPreview && !replacing && !draft.dirty {
                SettingsActions {
                    Button(ccText("Change folder access…", "更改文件夹权限…")) { replacing = true }
                        .accessibilityIdentifier("project-check-change")
                    Button(L10n.text("Remove folder access"), role: .destructive) {
                        removing = ProjectFolderRemoval(project.id, in: workspace)
                    }.accessibilityIdentifier("project-check-remove")
                }
                .disabled(!online)
            }
        }
    }

    private var options: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(ccText("Choose the folder containing the check.sh script you reviewed.",
                            "请选择包含已核对的 check.sh 脚本的文件夹。"))
                if workspace.isLocalMode {
                    Button(L10n.text("Choose folder…")) { choose() }
                        .accessibilityIdentifier("project-check-folder")
                    if let folder = draft.folder {
                        Text(verbatim: folder.path).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if !workspace.isLocalMode || draft.folder != nil {
                VStack(alignment: .leading, spacing: 6) {
                    DesktopPicker(L10n.text("Execution"), selection: Binding(
                        get: { draft.platform }, set: { draft.changePlatform($0) }
                    ), options: ProjectPlatform.allCases.map { DesktopOption($0, $0.pickerLabel) })
                    .accessibilityIdentifier("project-check-platform")
                    if draft.platform == .linux { LinuxPreparationNote() }
                    if draft.platform == .trustedMac {
                        Text(ccText("With this check, choose “Suggest file changes” below an eligible project reply. Preview and confirm each proposal. Direct editing requires separate file access.",
                                    "设置此检查后，可在符合条件的项目回复下点“建议文件修改”，逐次预览并确认。直接编辑须单独授予文件权限。"))
                            .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if draft.platform != .untrustedMac {
                    Toggle(L10n.text("Allow new Markdown reports here without overwriting files"),
                           isOn: Binding(get: { draft.canReport }, set: { draft.report($0) })).toggleStyle(.switch)
                }
            }
            if !workspace.isLocalMode {
                VStack(alignment: .leading, spacing: 6) {
                    ResourceChoiceButton(workspace: workspace, title: L10n.text("Choose folder…"), scope: scope) { selected in
                        guard matches, workspace.files.board.host == selected.scope.target,
                              scope(selected.scope.target) == selected.scope, selected.requester == workspace.deviceID
                        else { workspace.discardResource(selected); return }
                        draft.choose(selected)
                    }
                    if let selected = draft.selected, ready {
                        Text(verbatim: selected.name).textSelection(.enabled)
                    } else if draft.needsNewSelection || draft.selected != nil {
                        Text(ccText("Access or device changed. Choose the folder again.",
                                    "权限或设备已变化，请重新选择文件夹。"))
                            .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    }
                }
            }
            if ready && draft.platform == .trustedMac {
                Toggle(L10n.text("I reviewed and trust this macOS script."), isOn: $draft.trusted)
                    .toggleStyle(.switch)
            }
            if ready && binding != nil {
                Text(ccText("Saving replaces the current access for all chats in this project. Existing files and reports stay in place.",
                            "保存后，此项目所有对话将改用新权限。已有文件和报告保留在原处。"))
                    .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            DesktopSectionHeader(binding == nil ? ccText("Check folder", "检查文件夹") : ccText("New access", "新权限"))
        }
    }

    private func save() {
        guard let device = workspace.deviceID, let session = ChatSession(workspace), !working,
              online, matches, ready, draft.permitsSelection else { return }
        working = true
        Task {
            defer { working = false }
            guard session == ChatSession(workspace), matches, ready else { return }
            if let folder = draft.folder, workspace.isLocalMode {
                let choice = ProjectFolderChoice(project: project.id, area: areaID, device: device,
                    folder: folder, platform: draft.platform, canReport: draft.canReport, previous: draft.previous)
                guard await workspace.bindCheckFolder(choice) else { return }
            } else if let selected = draft.selected, !workspace.isLocalMode {
                await workspace.bindRemoteCheckFolder(selected, for: scope(selected.scope.target))
                guard workspace.error == nil else { return }
            } else { return }
            guard session == ChatSession(workspace), let updated = workspace.state.projects.first(where: {
                $0.id == project.id && $0.areaID == areaID
            })?.checkBinding, updated.id != draft.previous,
                  updated.platform == draft.platform, updated.canReport == draft.canReport else { return }
            draft = ProjectCheckDraft(previous: updated.id)
            replacing = false
        }
    }

    private func choose() {
        guard workspace.isLocalMode, online, matches, !choosing,
              let parent = owner.window, parent.attachedSheet == nil, let session = ChatSession(workspace) else { return }
        let previous = draft.previous
        choosing = true
        let panel = NSOpenPanel()
        panel.message = SidebarName.project(project, in: workspace.state.projects) + "\n" +
            ccText("Choose the folder containing the check.sh script you reviewed.",
                   "请选择包含已核对的 check.sh 脚本的文件夹。")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: parent) { result in
            choosing = false
            guard result == .OK, let url = panel.url, session == ChatSession(workspace),
                  workspace.isLocalMode, owner.window === parent else { return }
            // A peer may have replaced the access while the panel was open.
            // Keep the original grant so that conflict blocks this stale save.
            var selection = ProjectCheckDraft(previous: previous)
            selection.choose(url)
            draft = selection
        }
    }
}
