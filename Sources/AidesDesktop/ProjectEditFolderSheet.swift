import AidesCore
import SwiftUI

private extension ProjectEditMode {
    var title: String {
        switch self {
        case .readOnly: L10n.text("Read only")
        case .ask: L10n.text("Ask every time")
        case .direct: L10n.text("Allow direct edits")
        }
    }

    var detail: String {
        switch self {
        case .readOnly: L10n.text("Aides can read files in scope and suggest changes. It can’t write them.")
        case .ask: L10n.text("Review the changes before Aides writes any files.")
        case .direct: L10n.text("If the chat allows it, eligible actions can create or edit ordinary text files without another review. On a weekly reading report, “Save original to project…” requires a new file name and won’t overwrite files. You have at least 24 hours to undo verified changes from the reply. Moves, deletions and risky changes still require review or are blocked.")
        }
    }
}

private func folderFailure(_ error: Error) -> String {
    switch error {
    case ServerError.response(404, _), ServerError.response(426, _):
        L10n.text("Update the workspace host to manage file access. Older hosts only support previews and individual approvals.")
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
                    Text(L10n.text("No folder authorized for project chats."))
                        .foregroundStyle(DesktopSecondary())
                }
            }
            Button(L10n.text("Manage project file access…")) {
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
            DesktopPicker(L10n.text("Access", id: "projectEditFolderSheet.access"), selection: $draft.mode,
                          options: ProjectEditMode.allCases.map { DesktopOption($0, $0.title) })
                .accessibilityIdentifier("project-edit-mode")
            if draft.needsReversibleGrant {
                Text(L10n.text("This older grant can’t undo file creation or deletion, so both are blocked. Choose Read only, or revoke access and authorize the folder again."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            } else {
                Text(draft.mode.detail).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if draft.mode != .readOnly {
                    Text(L10n.text("A chat message alone won’t edit files. When available, choose “Suggest file changes” below a project reply. Preview the changes, then confirm separately to write."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
            }
            Toggle(L10n.text("Include subfolders"), isOn: $draft.recursive)
                .toggleStyle(.switch).accessibilityIdentifier("project-edit-recursive")
            Text(L10n.text("Exclude files or folders"))
            TextField("", text: $draft.exclusions, prompt: Text(verbatim: L10n.text("drafts/private")), axis: .vertical)
                .lineLimit(1...5).desktopInput(.multiline)
                .accessibilityLabel(L10n.text("Excluded paths"))
                .accessibilityIdentifier("project-edit-exclusions")
            Text(draft.pathsValid
                 ? L10n.text("Optional. Enter one relative path per line. Excluded folders and their contents can’t be read or changed.")
                 : L10n.text("Use distinct relative paths without “..” or protected names. Limit 64 entries and 4 KiB."))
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
                DesktopSectionHeader(L10n.text("Project file access"))
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(L10n.text("Close"), action: close)
                    .disabled(busy || blocked).keyboardShortcut(.cancelAction)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if current {
                        SettingsDetail(L10n.text("Project"), value: projectName)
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
                Button(L10n.text("Save access")) { confirming = change() }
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
        .alert(L10n.text("Change project file access?"), isPresented: Binding(
            get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming
        ) { request in
            Button(request.remove ? L10n.text("Revoke access", id: "projectEditFolderSheet.revokeAccess") : L10n.text("Save access"),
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
                SettingsDetail(L10n.text("Current folder"), value: binding.folder)
                SettingsDetail(L10n.text("Resource device"), value: workspace.deviceLabel(binding.target))
                SettingsDetail(L10n.text("Saved access"), value: binding.access.mode.title)
                if !state.available {
                    Text(L10n.text("Folder unavailable. Restore access on the original Mac, choose another folder or revoke access."))
                        .foregroundStyle(DesktopWarning())
                }
                Button(L10n.text("Revoke file access…"), role: .destructive) {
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
            Text(L10n.text("Choose only the folder you want to share. File access doesn’t authorize scripts or cloud sharing."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            ResourceChoiceButton(workspace: workspace,
                                 title: state.binding == nil ? L10n.text("Choose folder…") : L10n.text("Choose another folder…"),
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
                SettingsDetail(L10n.text("Selected folder"), value: selected.name)
            } else if canChoose, draft.valid, draft.needsPicker(host: host), state.binding != nil || draft.requiresSelection {
                Text(L10n.text("Choose the folder on the selected Mac to authorize this scope."))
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
                Text(L10n.text("This Mac is unavailable for a new selection. Keep the current target or explicitly choose another Mac."))
                    .foregroundStyle(DesktopWarning())
            }
            if let discoveryError {
                Text(discoveryError).foregroundStyle(DesktopWarning())
                Button(L10n.text("Retry")) { discover = UUID() }
            } else if peers.isEmpty || !canChoose {
                Text(L10n.text("To use another Mac, open Aides there and connect it to this workspace."))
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
            return L10n.text("Access changed. Cancel and check again.")
        }
        var lines = [projectName, workspace.deviceLabel(request.target)]
        if let folder = request.remove ? state?.binding?.folder : draft.selected?.name ?? state?.binding?.folder {
            lines.append(folder)
        }
        if let access = request.access {
            if let prior = state?.binding, request.ticket != nil {
                let previous = workspace.deviceLabel(prior.target) + " / " + prior.folder
                lines.append(L10n.text("Replaces access to \(previous)."))
            }
            lines.append(access.mode.title)
            lines.append(access.recursive ? L10n.text("Include subfolders") : L10n.text("This folder only"))
            if !access.exclusions.isEmpty { lines.append(L10n.text("Excluded paths") + " (\(access.exclusions.count))") }
            lines.append(L10n.text("Applies to this project on all paired devices. Only new requests can use this access."))
        } else {
            lines.append(L10n.text("Revoke this project’s access on all paired devices. Files and separate check permissions are kept."))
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
                feedback = request.remove ? L10n.text("File access revoked.") :
                    L10n.text("Access saved. Start a new file action from a project reply to use it.")
            } catch {
                guard current else { return }
                draft.invalidate()
                feedback = L10n.text("Couldn’t verify this change. Check the latest access before trying again.")
                self.error = folderFailure(error)
            }
        }
    }
}
