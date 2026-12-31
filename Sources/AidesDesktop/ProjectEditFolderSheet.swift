import AidesCore
import SwiftUI

private extension ProjectEditMode {
    var title: String {
        switch self {
        case .readOnly: ccText("Read only", "只读")
        case .ask: ccText("Ask every time", "每次询问")
        case .direct: ccText("Allow direct edits", "允许直接编辑")
        }
    }

    var detail: String {
        switch self {
        case .readOnly: ccText("Aides can read files in scope and suggest changes. It can’t write them.",
                               "Aides 可读取范围内的文件并提出建议，不能写入。")
        case .ask: ccText("Review the changes before Aides writes any files.",
                          "每次写入前，先由你复核具体改动。")
        case .direct: ccText("If the chat allows it, eligible actions can create or edit ordinary text files without another review. On a weekly reading report, “Save original to project…” requires a new file name and won’t overwrite files. You have at least 24 hours to undo verified changes from the reply. Moves, deletions and risky changes still require review or are blocked.",
                             "对话权限允许时，符合条件的操作可直接新建或修改普通文本文件。例如，在阅读周报上点“原版存入项目…”须使用新文件名，不会覆盖已有文件。核验成功后至少 24 小时内可在回复中撤销。移动、删除和高风险改动仍需复核或会被阻止。")
        }
    }
}

private func folderFailure(_ error: Error) -> String {
    switch error {
    case ServerError.response(404, _), ServerError.response(426, _):
        ccText("Update the workspace host to manage file access. Older hosts only support previews and individual approvals.",
               "请更新工作区主机以管理文件权限。旧版主机仅支持预览和逐次确认。")
    default: ResourceNotice.message(error)
    }
}

struct ProjectEditFolderEntry: View {
    let workspace: Workspace
    let project: UUID
    let area: UUID
    @ViewState private var opened: ProjectEditFolderContext?
    @ViewState private var state: ProjectEditFolderState?
    @ViewState private var warning: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let warning {
                Text(warning).foregroundStyle(DesktopWarning())
            } else if let state {
                if let binding = state.binding {
                    SettingsDetail(binding.folder, value: state.available ? binding.access.mode.title : L10n.text("Unavailable"))
                    SettingsDetail(L10n.text("Resource device"), value: workspace.deviceLabel(binding.target))
                } else {
                    Text(ccText("No folder authorized for project chats.", "尚未给项目对话授权文件夹。"))
                        .foregroundStyle(DesktopSecondary())
                }
            }
            Button(ccText("Manage project file access…", "管理项目文件权限…")) {
                opened = ProjectEditFolderContext(workspace, project: project, area: area)
            }
            .accessibilityIdentifier("project-file-access")
            .disabled(ChatSession(workspace) == nil || workspace.isWorking || workspace.isPreview)
        }
        .privacySensitive()
        .sheet(item: $opened) { ProjectEditFolderSheet(workspace: workspace, context: $0) }
        .task(id: opened == nil ? workspace.state.revision : nil) {
            guard opened == nil, let context = ProjectEditFolderContext(workspace, project: project, area: area) else { return }
            do {
                state = try await context.request(in: workspace)
                warning = nil
            } catch {
                guard !Task.isCancelled, context.current(in: workspace) else { return }
                state = nil
                warning = folderFailure(error)
            }
        }
    }
}

struct ProjectEditFolderFields: View {
    @Binding var draft: ProjectEditFolderDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            DesktopPicker(ccText("Access", "文件权限"), selection: $draft.mode,
                          options: ProjectEditMode.allCases.map { DesktopOption($0, $0.title) })
                .accessibilityIdentifier("project-edit-mode")
            if draft.needsReversibleGrant {
                Text(ccText("This older grant can’t undo file creation or deletion, so both are blocked. Choose Read only, or revoke access and authorize the folder again.",
                            "旧授权无法保证撤销新建或删除操作，已阻止这两项操作。可改为只读，或撤销权限后重新授权文件夹。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            } else {
                Text(draft.mode.detail).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if draft.mode != .readOnly {
                    Text(ccText("A chat message alone won’t edit files. When available, choose “Suggest file changes” below a project reply. Preview the changes, then confirm separately to write.",
                                "只发送聊天消息不会改动文件。项目回复下如有“建议文件修改”，可点开后选取文件并预览，另行确认后才会写入。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
            }
            Toggle(ccText("Include subfolders", "包含子文件夹"), isOn: $draft.recursive)
                .toggleStyle(.switch).accessibilityIdentifier("project-edit-recursive")
            Text(ccText("Exclude files or folders", "排除文件或文件夹"))
            TextField("", text: $draft.exclusions, prompt: Text(verbatim: ccText("drafts/private", "草稿/内部")), axis: .vertical)
                .lineLimit(1...5).desktopInput(.multiline)
                .accessibilityLabel(ccText("Excluded paths", "排除路径"))
                .accessibilityIdentifier("project-edit-exclusions")
            Text(draft.pathsValid
                 ? ccText("Optional. Enter one relative path per line. Excluded folders and their contents can’t be read or changed.",
                          "可选。每行填写一个相对路径。排除的文件夹及其内容均不可读取或修改。")
                 : ccText("Use distinct relative paths without “..” or protected names. Limit 64 entries and 4 KiB.",
                          "请填写不重复的相对路径，避开“..”和受保护名称。最多 64 项，总计不超过 4 KiB。"))
                .desktopUIFont(.callout)
                .foregroundStyle(draft.pathsValid ? AnyShapeStyle(DesktopSecondary()) : AnyShapeStyle(DesktopWarning()))
        }.fixedSize(horizontal: false, vertical: true)
    }
}

struct ProjectEditFolderSheet: View {
    let workspace: Workspace
    let context: ProjectEditFolderContext
    @Environment(\.dismiss) private var dismiss
    @ViewState private var state: ProjectEditFolderState?
    @ViewState private var draft = ProjectEditFolderDraft()
    @ViewState private var error: String?
    @ViewState private var feedback: String?
    @ViewState private var busy = false
    @ViewState private var blocked = false
    @ViewState private var dirty = false
    @ViewState private var closing: Bool?
    @ViewState private var confirming: ProjectEditFolderChange?
    @ViewState private var refresh = UUID()
    @ViewState private var remoteDevices = Set<UUID>()
    @ViewState private var discoveryError: String?
    @ViewState private var discover = UUID()

    private struct ReadKey: Equatable {
        let revision: Int
        let host: UUID?
        let refresh: UUID
        let saving: Bool
        let peers: Set<UUID>
    }

    private var host: UUID? { workspace.files.board.host }
    private var target: UUID? { draft.target ?? host }
    private var canChoose: Bool {
        guard let host, let target else { return false }
        return target == host || remoteDevices.contains(target)
    }
    private var current: Bool { context.current(in: workspace) }
    private var conflict: Bool { state?.binding != draft.baseline }
    private var key: ReadKey { ReadKey(revision: workspace.state.revision, host: host, refresh: refresh, saving: busy, peers: remoteDevices) }
    private var projectName: String {
        guard let project = workspace.state.projects.first(where: { $0.id == context.project }) else { return "" }
        return SidebarName.project(project, in: workspace.state.projects)
    }

    private func change(remove: Bool = false) -> ProjectEditFolderChange? {
        guard current, let state, error == nil, !busy, !workspace.isWorking else { return nil }
        return draft.change(in: state, host: host, requester: context.requester, remove: remove, remoteDevices: remoteDevices)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                DesktopSectionHeader(ccText("Project file access", "项目文件权限"))
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(L10n.text("Close"), action: close)
                    .disabled(busy || blocked).keyboardShortcut(.cancelAction)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if current {
                        SettingsDetail(ccText("Project", "项目"), value: projectName)
                        if let error {
                            Text(error).foregroundStyle(DesktopWarning())
                            Button(L10n.text("Retry")) { refresh = UUID() }
                        } else if let state {
                            details(state)
                        } else { ProgressView().controlSize(.small) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(2)
            }.disabled(busy)
            if let feedback { Text(feedback).desktopUIFont(.callout) }
            Divider()
            SettingsActions(alignment: .trailing) {
                if draft.dirty, let state, error == nil {
                    Button(L10n.text("Discard changes")) { reset(to: state) }.disabled(busy || blocked)
                }
                Button(ccText("Save access", "保存权限")) { confirming = change() }
                    .buttonStyle(.desktopFlatProminent).disabled(change() == nil || blocked)
                    .accessibilityIdentifier("project-edit-save")
            }
        }
        .privacySensitive().desktopUIFont(.body).buttonStyle(.desktopFlat).padding(18)
        .background { Color.clear.preference(key: SettingsBusyKey.self, value: busy || confirming != nil) }
        .preference(key: SettingsDraftKey.self, value: draft.dirty)
        .managementDraftGuard(dirty: $dirty, blocked: $blocked, pending: $closing) { _ in dismiss() }
        .modalBackdropDismiss(disabled: busy || blocked || confirming != nil || closing != nil) { close() }
        .managementSheetSize(SourcePanel.size(width: 560, height: 650))
        .onChange(of: current, initial: true) { if !current { dismiss() } }
        .onChange(of: host) {
            draft.invalidate()
            confirming = nil
            remoteDevices = []
            discover = UUID()
        }
        .onChange(of: canChoose) {
            if !canChoose, draft.selected != nil { draft.invalidate(); confirming = nil }
        }
        .onChange(of: draft.selected) { old, _ in
            if current { workspace.discardResource(old) }
        }
        .onChange(of: draft.dirty) { if draft.dirty { feedback = nil } }
        .onDisappear { if current { workspace.discardResource(draft.selected) } }
        .task(id: discover) { await discoverDevices() }
        .task(id: key) { await read() }
        .alert(ccText("Change project file access?", "更改项目文件权限？"), isPresented: Binding(
            get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming
        ) { request in
            Button(request.remove ? ccText("Revoke access", "撤销权限") : ccText("Save access", "保存权限"),
                   role: request.remove ? .destructive : nil) { save(request) }
                .disabled(change(remove: request.remove) != request)
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { request in
            Text(verbatim: summary(request))
        }
    }

    private func close() {
        guard !busy, !blocked, confirming == nil, closing == nil else { return }
        if draft.dirty { closing = true } else { dismiss() }
    }

    @ViewBuilder private func details(_ state: ProjectEditFolderState) -> some View {
        if let binding = state.binding {
            VStack(alignment: .leading, spacing: 6) {
                SettingsDetail(ccText("Current folder", "当前文件夹"), value: binding.folder)
                SettingsDetail(L10n.text("Resource device"), value: workspace.deviceLabel(binding.target))
                SettingsDetail(ccText("Saved access", "已保存权限"), value: binding.access.mode.title)
                if !state.available {
                    Text(ccText("Folder unavailable. Restore access on the original Mac, choose another folder or revoke access.",
                                "当前文件夹不可用。请在原设备恢复访问、重新选择文件夹或撤销权限。"))
                        .foregroundStyle(DesktopWarning())
                }
                Button(ccText("Revoke file access…", "撤销文件权限…"), role: .destructive) {
                    confirming = change(remove: true)
                }.disabled(change(remove: true) == nil).accessibilityIdentifier("project-edit-revoke")
            }
            Divider()
        }
        if conflict {
            Text(L10n.text("Folder access changed elsewhere. Review the new access and choose the folder again."))
                .foregroundStyle(DesktopWarning())
        } else {
            devicePicker
            ProjectEditFolderFields(draft: $draft)
            Text(ccText("Choose only the folder you want to share. File access doesn’t authorize scripts or cloud sharing.",
                        "只选择需要授权的文件夹。文件权限不包含运行脚本或向云端发送内容。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            ResourceChoiceButton(workspace: workspace,
                                 title: state.binding == nil ? L10n.text("Choose folder…") : ccText("Choose another folder…", "重新选择文件夹…"),
                                 scope: { draft.scope(host: $0, project: context.project, area: context.area) }) { resource in
                guard current, !conflict, draft.choose(resource, host: host, project: context.project, area: context.area,
                                                        requester: context.requester, remoteDevices: remoteDevices) else {
                    if current { workspace.discardResource(resource) }
                    return
                }
            }
            .disabled(!canChoose || !draft.valid || workspace.isWorking)
            .accessibilityIdentifier("project-edit-folder")
            if let selected = draft.selected {
                SettingsDetail(ccText("Selected folder", "已选文件夹"), value: selected.name)
            } else if canChoose, draft.valid, draft.needsPicker(host: host), state.binding != nil || draft.requiresSelection {
                Text(ccText("Choose the folder on the selected Mac to authorize this scope.",
                            "请在所选 Mac 上重新选择文件夹，确认此次授权范围。"))
                    .foregroundStyle(DesktopWarning())
            }
        }
    }

    @ViewBuilder private var devicePicker: some View {
        if let host, let target {
            let peers = workspace.state.devices.map(\.id).filter { remoteDevices.contains($0) && $0 != host }
            let choices = [host] + peers + (target != host && !peers.contains(target) ? [target] : [])
            DesktopPicker(L10n.text("Resource device"),
                          selection: Binding(get: { target }, set: { draft.target = $0 }),
                          options: choices.map {
                              DesktopOption($0, workspace.deviceLabel($0), systemImage: workspace.deviceSymbol($0),
                                            disabled: $0 != host && !remoteDevices.contains($0))
                          })
                .accessibilityIdentifier("project-edit-device")
            if !canChoose {
                Text(ccText("This Mac is unavailable for a new selection. Keep the current target or explicitly choose another Mac.",
                            "当前设备暂时无法选择文件夹。可保留原设备，或手动选择其他 Mac。"))
                    .foregroundStyle(DesktopWarning())
            }
            if let discoveryError {
                Text(discoveryError).foregroundStyle(DesktopWarning())
                Button(L10n.text("Retry")) { discover = UUID() }
            } else if peers.isEmpty || !canChoose {
                Text(ccText("To use another Mac, open Aides there and connect it to this workspace.",
                            "要使用其他 Mac，请在该设备上打开 Aides 并连接到此工作区。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        } else {
            Text(L10n.text("The workspace host has not registered yet. Open Aides there and retry."))
                .foregroundStyle(DesktopWarning())
        }
    }

    private func discoverDevices() async {
        guard let host else { return }
        while current, !Task.isCancelled, host == self.host {
            do {
                let peers = try await context.remoteDevices(in: workspace)
                guard host == self.host, !Task.isCancelled else { return }
                remoteDevices = peers
                discoveryError = nil
            } catch {
                guard current, host == self.host, !Task.isCancelled else { return }
                remoteDevices = []
                discoveryError = ResourceNotice.message(error)
                return
            }
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
        }
    }

    private func summary(_ request: ProjectEditFolderChange) -> String {
        guard change(remove: request.remove) == request else {
            return ccText("Access changed. Cancel and check again.", "权限已变化，请取消并重新核对。")
        }
        var lines = [projectName, workspace.deviceLabel(request.target)]
        if let folder = request.remove ? state?.binding?.folder : draft.selected?.name ?? state?.binding?.folder {
            lines.append(folder)
        }
        if let access = request.access {
            if let prior = state?.binding, request.ticket != nil {
                let previous = workspace.deviceLabel(prior.target) + " / " + prior.folder
                lines.append(ccText("Replaces access to \(previous).", "将替换对 \(previous) 的授权。"))
            }
            lines.append(access.mode.title)
            lines.append(access.recursive ? ccText("Include subfolders", "包含子文件夹") : ccText("This folder only", "仅此文件夹"))
            if !access.exclusions.isEmpty { lines.append(ccText("Excluded paths", "排除路径") + " (\(access.exclusions.count))") }
            lines.append(ccText("Applies to this project on all paired devices. Only new requests can use this access.",
                                "适用于所有已配对设备上的此项目。仅新请求可使用此权限。"))
        } else {
            lines.append(ccText("Revoke this project’s access on all paired devices. Files and separate check permissions are kept.",
                                "所有已配对设备上的此项目都将失去这项权限。保留文件和独立的项目检查权限。"))
        }
        return lines.joined(separator: "\n")
    }

    private func reset(to next: ProjectEditFolderState) {
        state = next
        draft = ProjectEditFolderDraft(next.binding)
        error = nil
        feedback = nil
    }

    private func read() async {
        guard current, !busy else { return }
        let start = key
        do {
            let next = try await context.request(in: workspace)
            guard key == start else { return }
            error = nil
            if draft.dirty {
                state = next
                if conflict { draft.invalidate(); confirming = nil }
            } else if state != next { reset(to: next) }
        } catch {
            guard !Task.isCancelled, current, start == key else { return }
            self.error = folderFailure(error)
            draft.invalidate()
            confirming = nil
        }
    }

    private func save(_ request: ProjectEditFolderChange) {
        guard change(remove: request.remove) == request else { return }
        let folder = draft.selected?.name ?? state?.binding?.folder
        busy = true
        Task {
            defer { busy = false }
            do {
                let next = try await context.request(in: workspace, save: request)
                guard request.remove || next.binding?.folder == folder else { throw ServerError.invalidResponse }
                reset(to: next)
                feedback = request.remove ? ccText("File access revoked.", "文件权限已撤销。") :
                    ccText("Access saved. Start a new file action from a project reply to use it.",
                           "权限已保存。请从项目回复中重新发起文件操作，以使用新权限。")
            } catch {
                guard current else { return }
                draft.invalidate()
                feedback = ccText("Couldn’t verify this change. Check the latest access before trying again.",
                                  "暂时无法核实此次变更。请先核对最新权限，再决定是否重试。")
                self.error = folderFailure(error)
            }
        }
    }
}
