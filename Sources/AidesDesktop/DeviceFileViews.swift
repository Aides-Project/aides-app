import AidesCore
import SwiftUI

extension Workspace {
    /// This describes the current workspace. The operation's executor can be a
    /// different Mac, and the active server mode says nothing about its route.
    var workspaceHostLabel: String {
        let mode = isLocalMode ? L10n.text("Local workspace") : L10n.text("Paired workspace")
        let host = deviceLabel(files.board.host, includeHost: false)
        return L10n.text("Workspace host") + " (" + mode + ")　" + host
    }

    func deviceLabel(_ id: UUID?) -> String {
        deviceLabel(id, includeHost: true)
    }

    func deviceLabel(_ id: UUID?, includeHost: Bool) -> String {
        guard let id else { return L10n.text("Unknown") }
        // Compare the names actually shown, including an alias that matches
        // another Mac's registered name. Only the UUID determines the target.
        let unknown = L10n.text("Unknown")
        var names = [UUID: String]()
        for device in state.devices {
            names[device.id] = device.name.trimmed.isEmpty ? unknown : device.name.trimmed
        }
        for profile in files.board.profiles {
            let alias = profile.alias.trimmed
            names[profile.id] = alias.isEmpty ? names[profile.id] ?? unknown : alias
        }
        for record in files.board.aliases ?? [] where !record.value.isEmpty {
            names[record.id] = record.value
        }
        let name = names[id] ?? unknown
        var label = name
        let peers = names.filter { $0.key != id && $0.value.caseInsensitiveCompare(name) == .orderedSame }
        if !peers.isEmpty {
            let short = String(id.uuidString.prefix(6))
            let matches = peers.keys.filter { $0.uuidString.hasPrefix(short) }
            if matches.isEmpty {
                label += " [" + short + "]"
            } else {
                let rank = matches.filter { $0.uuidString < id.uuidString }.count + 1
                label += " [" + short + "-" + String(rank) + "]"
            }
        }
        var roles = [String]()
        if deviceID == id { roles.append(L10n.text("This Mac")) }
        if includeHost, files.board.host == id { roles.append(L10n.text("Workspace host")) }
        return roles.isEmpty ? label : label + " (" + roles.joined(separator: ccText(", ", "、")) + ")"
    }
}

extension Workspace {
    /// The access page uses nil for *this* Mac. Chat and file plans use nil
    /// for automatic routing / no selection and must keep this Mac's UUID.
    var deviceAccessOptions: [DesktopOption<UUID?>] {
        let local = deviceID.map { [DesktopOption<UUID?>(nil, deviceLabel($0))] } ?? []
        return local + state.devices.filter { $0.id != deviceID }.map {
            DesktopOption<UUID?>($0.id, deviceLabel($0.id))
        }
    }

    func deviceTargetOptions(_ prompt: String) -> [DesktopOption<UUID?>] {
        [DesktopOption<UUID?>(nil, prompt)] + state.devices.map {
            DesktopOption<UUID?>($0.id, deviceLabel($0.id))
        }
    }
}

struct DeviceControls: View {
    let workspace: Workspace
    @ViewState private var editing = false
    private var files: DeviceSession { workspace.files }
    @ViewState private var target: UUID?
    private var selected: UUID? {
        guard let id = target ?? workspace.deviceID,
              workspace.state.devices.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    init(workspace: Workspace, target: UUID? = nil) {
        self.workspace = workspace
        _target = ViewState(initialValue:target == workspace.deviceID ? nil : target)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopPicker(L10n.text("Manage device access"), selection: $target, options: workspace.deviceAccessOptions)
                .accessibilityIdentifier("device-access-target")
                .help(workspace.deviceLabel(selected))
                .accessibilityValue(workspace.deviceLabel(selected))
                .disabled(editing || files.changingAccess)
                .onChange(of: workspace.state.devices.map(\.id)) {
                    if selected == nil { editing = false; target = nil }
                }
                .onChange(of: files.board.aliases?.map(\.id)) {
                    if let selected, files.board.aliases?.contains(where: { $0.id == selected }) != true {
                        editing = false
                        target = nil
                    }
                }
            if let selected {
                DeviceRegistrationStatus(workspace: workspace, device: selected)
            }
        }
        if let profile = files.board.profiles.first(where: { $0.id == selected }) {
            DevicePermissions(workspace:workspace, profile:profile)
        }
        if let selected, let current = files.board.aliases?.first(where: { $0.id == selected }) {
            DeviceAliasEditor(files: files, current: current, editing: $editing)
                .id(current.id)
        } else if files.board.aliases == nil, !files.board.profiles.isEmpty {
            Text(L10n.text("Update the workspace server to edit device aliases."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        if let warning = files.warning { Text(L10n.lookup(warning)).foregroundStyle(DesktopWarning()) }
    }
}

private struct DeviceRegistrationStatus: View {
    let workspace: Workspace
    let device: UUID

    var body: some View {
        let files = workspace.files
        let registration = files.registration
        let presence = workspace.presence(of: device)
        let active = device == workspace.deviceID
        let needsRetry = presence == .unknown || (active && presence != .checking &&
            (registration.issue != nil || presence != .online))
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: presence.label)
                .accessibilityIdentifier("device-registration-status")
            if presence == .unknown {
                switch registration.issue {
                case .incompatible:
                    Text(L10n.text("Device registration is unavailable. Check the workspace server version."))
                case .registration:
                    Text(L10n.text("This Mac could not register its capabilities."))
                default:
                    Text(L10n.text("Device status is unavailable. Check this Mac’s connection."))
                }
            } else if presence == .unsupported {
                Text(L10n.text("Update Aides on the target Mac to manage its access."))
            } else if presence == .unregistered && !active {
                Text(L10n.text("Reconnect the selected Mac to register its capabilities."))
            } else if presence == .offline && !active {
                Text(L10n.text("The target Mac is offline. Reconnect it and try again."))
            } else if active && registration.issue == .proof {
                Text(L10n.text("Open the installed Aides app on the workspace host and retry verification."))
            }
            if needsRetry {
                Button(L10n.text("Retry")) { registration.retry() }
                    .disabled(registration.checking)
                    .accessibilityIdentifier("device-registration-retry")
            }
        }
        .desktopUIFont(.callout)
        .foregroundStyle(DesktopSecondary())
    }
}

private struct DevicePermissions: View {
    let workspace: Workspace
    let profile: DeviceProfile
    private var files: DeviceSession { workspace.files }
    private var local: Bool { profile.id == workspace.deviceID }
    private var legacyLocal: Bool { local && profile.access == nil }
    private var presence: DevicePresence { workspace.presence(of: profile.id) }
    private var canEnable: Bool {
        presence == .online && (legacyLocal || profile.access?.managed == true)
    }

    @ViewBuilder private var initiator: some View {
        if !local, let actor = workspace.deviceID {
            Text(verbatim: L10n.text("Initiator") + "　" + workspace.deviceLabel(actor))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
    }

    var body: some View {
        if !local && profile.access == nil {
            VStack(alignment: .leading, spacing: 6) {
                initiator
                Text(L10n.text("Update the workspace server to manage other devices."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                initiator
                if presence == .unknown {
                    Text(ccText("Showing the last known permissions. You can still revoke access.",
                                "显示上次读取的权限。你仍可撤销授权。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                } else if presence == .online && !canEnable {
                    Text(L10n.text("Update Aides on the target Mac to manage its access."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                Toggle(L10n.text("Allow system monitoring"), isOn:Binding(
                    get:{ profile.systemGrant != nil },
                    set:{ value in Task { await files.allowSystemSampling(value, on:profile) } }
                ))
                .toggleStyle(.switch).accessibilityIdentifier("device-monitoring")
                .disabled(files.changingAccess || (!canEnable && profile.systemGrant == nil))
                Text(L10n.text("Allow selected components to read CPU, memory and startup data volume usage. Turning this off invalidates previous selections."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle(L10n.text("Allow file actions"), isOn:Binding(
                    get:{ profile.enabled },
                    set:{ value in Task { await files.change(value ? .filesOn : .filesOff, on:profile) } }
                ))
                .toggleStyle(.switch).accessibilityIdentifier("device-file-actions")
                .disabled(files.changingAccess || (!profile.enabled && (!canEnable || profile.access?.pending != nil)))
                Text(L10n.text("Choose a folder in Device files in a chat. Turning this off stops sharing and cancels unfinished file plans."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                if let grant = profile.grant {
                    Label(grant.label, systemImage: "folder")
                    if local, let folder = files.folder, folder.grant == grant {
                        DisclosureGroup(ccText("Folder location", "文件夹位置")) {
                            Text(verbatim: folder.url.path).desktopUIFont(.callout).textSelection(.enabled)
                        }
                    }
                    Button(L10n.text("Stop sharing folder")) { Task { await files.change(.clearFolder, on:profile) } }
                        .disabled(files.changingAccess)
                    Text(ccText("Stops unfinished plans for this folder. Files stay on the device.",
                                "未完成的文件夹计划将停止。设备上的文件会保留。"))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
                FolderHandoff(workspace:workspace, profile:profile)
            }
        }
    }
}

private struct DeviceFolderButton: View {
    let files: DeviceSession
    let chat: Chat
    let request: UUID?
    @ViewState private var owner = WorkspacePresentation()

    var body: some View {
        Button(L10n.text("Choose a folder on this Mac…")) {
            Task { await files.choose(chat, request: request, owner: owner) }
        }
        .background { WorkspaceWindowAnchor(owner: owner).allowsHitTesting(false).accessibilityHidden(true) }
        .accessibilityIdentifier("device-choose-folder")
        .disabled(files.changingAccess)
    }
}

private struct FolderHandoff: View {
    let workspace: Workspace
    let profile: DeviceProfile

    var body: some View {
        if let pending = profile.access?.pending {
            VStack(alignment:.leading, spacing:6) {
                SettingsDetail(L10n.text("Folder requested by"), value: workspace.deviceLabel(pending.requester))
                SettingsDetail(L10n.text("Target device"), value: workspace.deviceLabel(profile.id))
                Text(L10n.text("Expires at \(pending.expires.deviceTimestamp)"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                if let chat = workspace.state.chats.first(where:pending.matches) {
                    let area = workspace.state.areas.first { $0.id == pending.area }?.name
                    let project = workspace.state.projects.first { $0.id == pending.project }?.name
                    Text(verbatim: [area, project, chat.title].compactMap { $0 }.joined(separator: " → "))
                    if pending.expires <= .now {
                        Text(ccText("This request expired. Request a folder again from the chat.",
                                    "请求已过期。请从对话重新请求选择文件夹。"))
                    } else if profile.id == workspace.deviceID {
                        Text(L10n.text("Choose a folder here to enable file actions and share its file names. Reading or changing files still requires a separate plan."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        DeviceFolderButton(files: workspace.files, chat: chat, request: profile.access?.fileVersion)
                            .disabled(workspace.presence(of: profile.id) != .online)
                    } else {
                        Text(L10n.text("On the target Mac, open Settings → Devices and choose a folder. Its bookmark stays on that Mac."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                } else {
                    Text(L10n.text("This item is no longer available."))
                }
                Button(L10n.text("Cancel folder request")) {
                    Task { await workspace.files.change(.cancelFolder, on:profile) }
                }
            }
            .disabled(workspace.files.changingAccess)
        }
    }
}

struct TargetPicker: View {
    let workspace: Workspace
    let chat: Chat
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let target = workspace.files.targets[chat.id] {
                DecisionLabels(lines: [workspace.workspaceHostLabel,
                    L10n.text("Target device") + "　" + workspace.deviceLabel(target, includeHost: false)])
            } else {
                DecisionLabels(lines: [workspace.workspaceHostLabel])
            }
            DesktopPicker(L10n.text("Target device"), selection: Binding(
                get: { workspace.files.targets[chat.id] },
                set: { workspace.files.targets[chat.id] = $0; close() }
            ), options: workspace.deviceTargetOptions(L10n.text("Automatic")), allowsReselection: true)
        }
    }
}

extension FileAction {
    var title: String {
        switch self {
        case .save: L10n.text("Save Markdown")
        case .list: L10n.text("List files")
        case .read: L10n.text("Read file")
        case .rename: L10n.text("Rename file")
        case .folder: L10n.text("Create folder")
        case .organize: L10n.text("Move files by extension")
        }
    }
}

struct FileReview: View {
    let workspace: Workspace
    let ticket: FileTicket
    @Environment(\.desktopPalette) private var palette
    @ViewState private var preview: String?
    @ViewState private var submitting = false
    private var b: FileBasis { ticket.basis }
    private var files: DeviceSession { workspace.files }
    private var review: DeviceFilePlanPresentation {
        DeviceFilePlanPresentation(ticket, profile: files.board.profiles.first { $0.id == b.target },
                                   readFailed: files.registration.readFailed)
    }

    var body: some View {
        let state = review
        VStack(alignment: .leading, spacing: 8) {
            SettingsPairLayout {
                Text(verbatim: b.action.title).desktopUIFont(.headline)
                Text(verbatim: state.label).desktopUIFont(.callout)
            }
            DecisionLabels(lines: DecisionDevices(origin: b.origin, executor: b.target, approver: ticket.approver)
                .labels(in: workspace, reviewing: ticket.status == .pending))
            if let grant = state.grant {
                Label(grant.label, systemImage: "folder")
            }
            if state.uncertain {
                Text(ccText("The plan couldn’t be verified. Refresh before deciding.",
                            "无法核实计划，请刷新后再决定。")).foregroundStyle(DesktopWarning())
                Button(L10n.text("Refresh")) { files.registration.retry() }
                    .disabled(files.registration.checking)
            } else if ticket.status == .unknown {
                Text(ccText("Check the folder on the target Mac before starting another plan.",
                            "请先在目标 Mac 上核对文件夹，再发起其他计划。")).foregroundStyle(DesktopWarning())
            } else if state.canCancel {
                Text(L10n.text("Expires at \(b.expires.deviceTimestamp)"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                if state.grant == nil {
                    Text(L10n.text("The plan changed or access expired. Review the device and folder."))
                        .foregroundStyle(DesktopWarning())
                } else if workspace.presence(of: b.target) == .offline {
                    Text(ccText("The target Mac needs to reconnect before the plan expires.",
                                "目标 Mac 需要在计划到期前重新连接。")).foregroundStyle(DesktopWarning())
                }
                if ticket.status == .dispatched {
                    ProgressView(value: Double(ticket.outcomes.filter { $0 != .ready }.count),
                                 total: Double(b.steps.count))
                        .accessibilityLabel(L10n.text("In progress"))
                }
            }
            if b.action == .save {
                Text(b.artifact == nil ? L10n.text("Verified project report") : L10n.text("Selected assistant response"))
                SettingsPairLayout {
                    Text(verbatim: L10n.text("Workspace host") + " → " + workspace.deviceLabel(b.target))
                    Text(verbatim: "\(b.bytes) B").desktopUIFont(.callout)
                }
            } else if b.action == .read {
                Text(L10n.text("Send up to 64 KiB to the host for a private preview. No model access."))
            }
            if state.partialFailure {
                Text(ticket.outcomes.contains(.skipped)
                     ? ccText("Existing files were skipped. Check only the failed items on the target Mac.",
                              "同名文件已跳过。请在目标 Mac 上只核对失败项。")
                     : ccText("Check the failed items on the target Mac. Don’t repeat completed steps.",
                              "请在目标 Mac 上核对失败项，避免重复处理已完成的文件。"))
                    .foregroundStyle(DesktopWarning())
            } else if b.steps.contains(where: \.conflict) {
                if ticket.status == .pending && !ticket.outcomes.contains(.ready) {
                    Text(ccText("All destinations already exist. Cancel this plan to choose another name.",
                                "目标名称已存在。请取消计划后换一个名称。")).foregroundStyle(DesktopWarning())
                } else {
                    Text(ccText("Existing destinations are skipped. No files will be overwritten.",
                                "已有同名项目会跳过，不会覆盖文件。")).foregroundStyle(DesktopWarning())
                }
            }
            ForEach(Array(b.steps.enumerated()), id: \.element.id) { index, step in
                SettingsPairLayout {
                    Text(verbatim: DeviceFilePlanPresentation.path(step)).textSelection(.enabled)
                    if !state.uncertain {
                        Text(verbatim: DeviceFilePlanPresentation.status(ticket.outcomes[index].rawValue))
                            .foregroundStyle(DesktopSecondary())
                    }
                }
                .desktopUIFont(.callout)
                .accessibilityElement(children: .combine)
            }
            if let digest = b.digest {
                DisclosureGroup(ccText("Content digest", "内容摘要值")) {
                    Text(verbatim: digest).desktopUIFont(.caption, design: .monospaced).textSelection(.enabled)
                }
            }
            actions(state)
            if let preview, state.canView(on: workspace.deviceID) {
                Text(verbatim: preview).textSelection(.enabled).privacySensitive()
            }
        }
        .preference(key: SettingsBusyKey.self, value: submitting)
        .onChange(of: state.canView(on: workspace.deviceID)) { if !review.canView(on: workspace.deviceID) { preview = nil } }
        .onDisappear { preview = nil }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .foregroundStyle(palette.text.color)
        .background(palette.shade.color, in: RoundedRectangle(cornerRadius: 12))
    }

    private func actions(_ state: DeviceFilePlanPresentation) -> some View {
        SettingsActions {
            if state.canApprove {
                Button(L10n.text("Approve this plan")) {
                    submit {
                        guard review.canApprove else { return }
                        await files.decide(ticket, .decide)
                    }
                }
                .buttonStyle(.desktopFlatProminent)
            }
            if state.canCancel {
                Button(ccText("Cancel plan", "取消计划")) {
                    submit { await files.decide(ticket, .cancel) }
                }
            }
            if preview == nil && state.canView(on: workspace.deviceID) {
                Button(L10n.text("View once")) {
                    submit {
                        guard review.canView(on: workspace.deviceID) else { return }
                        let content = await files.readOnce(ticket)
                        if review.canView(on: workspace.deviceID) { preview = content }
                    }
                }
            }
            if submitting { ProgressView().controlSize(.small) }
        }
        .disabled(submitting || files.changingAccess)
    }

    private func submit(_ operation: @escaping @MainActor () async -> Void) {
        guard !submitting, let session = ChatSession(workspace) else { return }
        submitting = true
        Task {
            defer { submitting = false }
            guard session == ChatSession(workspace), files.board.tickets.contains(ticket) else { return }
            await operation()
        }
    }
}

struct DeviceFilePanel: View {
    let workspace: Workspace
    let chat: Chat
    @Environment(\.dismiss) private var dismiss
    @ViewState private var target: UUID?
    @ViewState private var action: FileAction?
    @ViewState private var source = ""
    @ViewState private var name = ""
    @ViewState private var artifact: UUID?
    @ViewState private var page: FolderPage?
    @ViewState private var loading: UUID?
    @ViewState private var pageIssue: String?
    @ViewState private var previewing = false
    @ViewState private var exit = ChatSheetExit()
    @ViewState private var session: ChatSession?
    @ViewState private var size: CGSize

    init(workspace: Workspace, chat: Chat) {
        self.workspace = workspace
        self.chat = chat
        _session = ViewState(initialValue: ChatSession(workspace))
        let available = ManagementLayout.preferred(NSApp?.keyWindow)
        _size = ViewState(initialValue: CGSize(width: min(650, available.width), height: min(660, available.height)))
    }

    static func isCurrent(_ chat: Chat, session: ChatSession?, in workspace: Workspace) -> Bool {
        guard session != nil, session == ChatSession(workspace) else { return false }
        return workspace.state.chats.contains {
            $0.id == chat.id && $0.projectID == chat.projectID && $0.areaID == chat.areaID && $0.archivedAt == nil
        }
    }

    private struct BrowseScope: Equatable {
        let session: ObjectIdentifier
        let requester: UUID
        let initial: FolderPageQuery
    }
    private var scope: BrowseScope? {
        guard Self.isCurrent(chat, session: session, in: workspace),
              !blockedPlan, let profile, workspace.presence(of: profile.id) == .online,
              profile.available, profile.folderPaging == true,
              let grant = profile.grant, grant.matches(live), live.archivedAt == nil,
              let requester = workspace.deviceID else { return nil }
        return BrowseScope(session: ObjectIdentifier(files.registration), requester: requester,
                           initial: FolderPageQuery(grant, chat: chat.id, offset: 0))
    }
    private var visiblePage: FolderPage? {
        guard let page, let scope, page.probe.requester == scope.requester,
              let grant = profile?.grant, page.probe.query.matches(grant),
              page.probe.query.chat == live.id else { return nil }
        return page
    }
    private var entries: [FileEntry] {
        if profile?.folderPaging != true { return profile?.grant?.listing ?? [] }
        return visiblePage?.entries ?? []
    }
    private var files:DeviceSession { workspace.files }
    private var turn: DeviceTurn? { files.board.turns.first { $0.chat == chat.id } }
    private var resolved:UUID? { target ?? turn?.target }
    private var profile:DeviceProfile? { files.board.profiles.first { $0.id == resolved } }
    private var live:Chat { workspace.state.chats.first(where:{ $0.id == chat.id }) ?? chat }
    private var intent:FileAction { action ?? turn?.action ?? .list }
    private var blockedPlan: Bool {
        tickets.contains { DeviceFilePlanPresentation.blocksNewPlan($0, run: turn?.id) }
    }
    private var tickets:[FileTicket] {
        let ids = Set(workspace.state.tasks.filter { $0.chatID == chat.id }.map(\.id))
        return files.board.tickets.filter { ids.contains($0.basis.run) || $0.basis.run == turn?.id }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                DesktopSectionHeader(L10n.text("Device files"))
                Spacer()
                Button(L10n.text("Done")) { exit.request(dismiss) }.keyboardShortcut(.cancelAction)
                    .disabled(previewing || files.changingAccess || exit.blocked)
            }
            Divider()
            if Self.isCurrent(chat, session: session, in: workspace) {
                fileContent
            } else {
                Text(L10n.text("This item is no longer available."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .managementSheetSize(size)
        .chatSheetExit($exit, dirty: !blockedPlan && turn != nil && (!name.isEmpty || !source.isEmpty || artifact != nil),
                       blocked: previewing || files.changingAccess)
        .accessibilityIdentifier("chat-device-files")
        .task(id: scope) {
            page = nil
            pageIssue = nil
            loading = nil
            source = ""
            if scope != nil { await load(0) }
        }
        .onDisappear { loading = nil; page = nil }
    }

    private var fileContent: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:12) {
                Text(verbatim: live.title).desktopUIFont(.body, weight: .medium)
                if !blockedPlan {
                    DecisionLabels(lines: [workspace.workspaceHostLabel])
                    if turn?.clarify == true && target == nil {
                        Text(L10n.text("Which device should handle these files?")).desktopUIFont(.headline)
                    }
                    targetSelection
                    if let device = resolved {
                        selectedFolder(device)
                    } else if let own = workspace.deviceID, turn?.clarify != true {
                        if workspace.presence(of: own) == .online {
                            localFolder
                        } else {
                            DeviceRegistrationStatus(workspace: workspace, device: own)
                        }
                    }
                    if turn == nil { Text(L10n.text("Send a message to start a file plan.")) }
                }
                if let warning = files.warning { Text(L10n.lookup(warning)).foregroundStyle(DesktopWarning()) }
                ForEach(tickets.reversed()) { FileReview(workspace:workspace,ticket:$0) }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    @ViewBuilder private func selectedFolder(_ device: UUID) -> some View {
        let presence = workspace.presence(of: device)
        if presence != .online {
            DeviceRegistrationStatus(workspace: workspace, device: device)
            if let profile, profile.access?.pending != nil {
                FolderHandoff(workspace: workspace, profile: profile)
            }
        } else if let profile {
            if let grant = profile.grant, grant.matches(live), profile.enabled {
                Label(grant.label, systemImage: "folder")
                if let turn { proposal(turn) } else { browsing(profile) }
            }
            if device == workspace.deviceID {
                localFolder
            } else {
                remoteFolder(profile)
            }
        }
    }

    @ViewBuilder private var localFolder: some View {
        if let own = files.board.profiles.first(where: { $0.id == workspace.deviceID }) {
            if own.access?.pending != nil {
                FolderHandoff(workspace: workspace, profile: own)
            } else if own.access?.managed == false {
                Text(L10n.text("Update Aides on the target Mac to manage its access."))
            } else {
                DeviceFolderButton(files: files, chat: live, request: nil)
                    .disabled(previewing)
                Text(L10n.text("Share file names in this chat’s area and project. Reading or changing files requires a separate plan."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if own.grant != nil {
                    Text(L10n.text("Choosing another folder replaces the shared folder on this device and cancels its unfinished plans."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
            }
        }
    }

    private func load(_ offset: Int) async {
        guard let expected = scope, let grant = profile?.grant else { return }
        let nonce = UUID()
        loading = nonce
        pageIssue = nil
        source = ""
        defer { if loading == nonce { loading = nil } }
        do {
            let fresh = try await files.browse(FolderPageQuery(grant, chat: chat.id, offset: offset))
            guard scope == expected, loading == nonce, !Task.isCancelled else { return }
            page = fresh
        } catch {
            guard scope == expected, loading == nonce, !Task.isCancelled else { return }
            page = nil
            pageIssue = "Couldn’t load this folder. Check the target device and refresh."
        }
    }

    @ViewBuilder private func browsing(_ profile: DeviceProfile) -> some View {
        if profile.folderPaging != true {
            Text(L10n.text("Update Aides on the workspace server and target Mac to browse folder pages."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        } else if scope != nil {
            let offset = visiblePage?.probe.query.offset ?? 0
            SettingsActions {
                Button(L10n.text("Refresh")) { Task { await load(offset) } }
                    .accessibilityIdentifier("device-folder-refresh")
                if offset > 0 {
                    Button(L10n.text("Previous")) { Task { await load(offset - 64) } }
                        .accessibilityIdentifier("device-folder-previous")
                }
                if visiblePage?.more == true && offset < 4032 {
                    Button(L10n.text("Next")) { Task { await load(offset + 64) } }
                        .accessibilityIdentifier("device-folder-next")
                }
                if loading != nil || previewing { ProgressView().controlSize(.small) }
            }
            .disabled(loading != nil || previewing)
            if let pageIssue { Text(L10n.lookup(pageIssue)).foregroundStyle(DesktopWarning()) }
        }
        if loading == nil, pageIssue == nil, visiblePage != nil || profile.folderPaging != true {
            if entries.isEmpty {
                Text(ccText("No shared files on this page.", "此页没有可见的共享文件。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            } else if (intent == .read || intent == .rename) && entries.allSatisfy(\.directory) {
                Text(ccText("Only folders on this page. Choose a page with files.", "此页只有文件夹，请选择有文件的页面。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
        if intent == .list || turn == nil || intent == .organize {
            ForEach(entries) { item in
                Label { Text(verbatim: item.name) } icon: { Image(systemName: item.directory ? "folder" : "doc") }
            }
        }
    }

    private var targetSelection: some View {
        DesktopPicker(L10n.text("Target device"), selection: Binding(
            get: { resolved }, set: { target = $0; source = "" }
        ), options: workspace.deviceTargetOptions(L10n.text("Choose device")))
            .accessibilityIdentifier("device-files-target")
            .disabled(previewing || files.changingAccess)
            .help(resolved.map { workspace.deviceLabel($0) } ?? L10n.text("Choose device"))
    }

    @ViewBuilder private func remoteFolder(_ target: DeviceProfile) -> some View {
        if target.access?.pending != nil {
            FolderHandoff(workspace:workspace, profile:target)
        } else if target.access?.managed != true {
            Text(L10n.text("Update Aides on the target Mac to manage its access."))
        } else {
            Button(L10n.text("Request folder selection")) {
                Task { await files.change(.requestFolder, on:target, chat:chat) }
            }
            .disabled(files.changingAccess || previewing)
            Text(verbatim: ccText("Choose the folder on ", "请在此设备上选择文件夹　") + workspace.deviceLabel(target.id))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if target.grant != nil {
                Text(L10n.text("Choosing another folder replaces the shared folder on this device and cancels its unfinished plans."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        }
    }

    @ViewBuilder private func proposal(_ turn:DeviceTurn) -> some View {
        if let profile, let grant = profile.grant, grant.matches(live) {
            DesktopPicker(L10n.text("Action"), selection: Binding(
                get: { intent }, set: { action = $0; source = ""; name = "" }
            ), options: FileAction.allCases.map { DesktopOption($0, $0.title) })
            .disabled(previewing)
            if [.list, .read, .rename, .organize].contains(intent) { browsing(profile) }
            if intent != .list {
                if intent == .read || intent == .rename {
                    DesktopPicker(L10n.text("File"), selection: $source, options:
                        [DesktopOption("", L10n.text("Choose file"))] + entries.filter { !$0.directory }.map {
                            DesktopOption($0.name, $0.name)
                        })
                    .disabled(loading != nil || previewing)
                    if !source.isEmpty { Text(verbatim: source).desktopUIFont(.callout).textSelection(.enabled) }
                }
                if intent == .organize { TextField(L10n.text("Extension (pdf)"),text:$source).desktopInput() }
                if intent == .save {
                    let responses = live.messages.filter { $0.role == .assistant && $0.privateReplyExpiry == nil }
                    DesktopPicker(L10n.text("Source"), selection: $artifact, options:
                        [DesktopOption<UUID?>(nil, L10n.text("Verified project report"))] + responses.map {
                            DesktopOption<UUID?>($0.id, String($0.text.prefix(70)))
                        })
                }
                if intent != .read {
                    TextField(intent == .save ? "Report.md" : L10n.text("Destination name"),text:$name).desktopInput()
                }
                let validDestination = DeviceFilePlanPresentation.validDestination(name, for: intent)
                if !validDestination && !name.isEmpty {
                    Text(intent == .save ? ccText("Use a file name ending in .md, without a path.", "请输入以 .md 结尾的文件名，不要包含路径。") :
                            ccText("Use a single valid name without a path.", "请输入有效名称，不要包含路径。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                }
                let needsPage = [.read, .rename, .organize].contains(intent) && profile.folderPaging == true
                Button(L10n.text("Preview plan")) {
                    let selected = visiblePage, expected = scope
                    let value = intent == .organize && source.isEmpty ? "pdf" : source
                    let operation = intent, destination = name, message = artifact
                    previewing = true
                    Task {
                        defer { previewing = false }
                        let ok = await files.propose(turn, grant: grant, action: operation, source: value,
                                                     name: destination, artifact: message, page: selected)
                        if !ok, let selected, needsPage, expected == scope, selected == visiblePage {
                            await load(selected.probe.query.offset)
                        }
                    }
                }
                .buttonStyle(.desktopFlatProminent)
                .disabled(!profile.available || previewing || files.changingAccess || loading != nil || (needsPage && visiblePage == nil)
                          || ((intent == .read || intent == .rename) && !entries.contains { !$0.directory && $0.name == source })
                          || !validDestination)
            }
        }
    }
}
