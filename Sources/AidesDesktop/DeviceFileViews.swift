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
        let needsRetry = presence == .unknown || (active && (registration.issue != nil || presence != .online))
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
    private static func status(_ raw:String) -> String {
        let labels = ["pending":"Needs approval","approved":"Approved","denied":"Cancelled","dispatched":"In progress",
                      "unknown":"Check result","verified":"Completed","failed":"Failed","ready":"Ready",
                      "skipped":"Skipped","done":"Done","unattempted":"Not attempted"]
        return L10n.lookup(labels[raw] ?? "Unknown")
    }
    private var b: FileBasis { ticket.basis }
    private var files: DeviceSession { workspace.files }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(verbatim:b.action.title + " · " + Self.status(ticket.status.rawValue)).desktopUIFont(.headline)
            DecisionLabels(lines: DecisionDevices(origin: b.origin, executor: b.target, approver: ticket.approver)
                .labels(in: workspace, reviewing: ticket.status == .pending))
            if let grant = files.board.profiles.first(where:{ $0.id == b.target })?.grant, grant.version == b.generation {
                Text(verbatim:grant.label + " · " + String(b.steps.count) + " · " + ticket.basis.expires.deviceTimestamp)
            }
            if ticket.status == .dispatched {
                ProgressView(value:Double(ticket.outcomes.filter { $0 != .ready }.count),total:Double(b.steps.count))
                    .accessibilityLabel(L10n.text("In progress"))
            }
            if b.action == .save {
                Text(b.artifact == nil ? L10n.text("Verified project report") : L10n.text("Selected assistant response"))
                Text(verbatim:L10n.text("Workspace host") + " → " + workspace.deviceLabel(b.target) + " · \(b.bytes) B")
                Text(verbatim:b.digest ?? "").desktopUIFont(.caption,design:.monospaced).textSelection(.enabled)
            } else if b.action == .read {
                Text(L10n.text("Send up to 64 KiB to the host for a private preview. No model access."))
            }
            ForEach(Array(b.steps.enumerated()),id:\.element.id) { index,step in
                let prefix = step.source.map { $0.name + " → " } ?? ""
                let path = (step.folder.map { $0 + "/" } ?? "") + step.name
                Text(verbatim:prefix + path + " · " + Self.status(ticket.outcomes[index].rawValue))
                    .desktopUIFont(.callout).textSelection(.enabled)
            }
            SettingsActions {
                if ticket.status == .pending {
                    Button(L10n.text("Approve this plan")) { Task { await files.decide(ticket,.decide) } }
                        .buttonStyle(.desktopFlatProminent)
                }
                if [.pending,.approved,.dispatched].contains(ticket.status) {
                    Button(L10n.text("Cancel")) { Task { await files.decide(ticket,.cancel) } }
                }
                if b.action == .read && ticket.status == .verified && b.caller == workspace.deviceID {
                    if preview == nil {
                        Button(L10n.text("View once")) { Task { preview = await files.readOnce(ticket) } }
                    }
                }
            }
            if let preview, files.board.profiles.first(where:{ $0.id == b.target })?.grant?.version == b.generation {
                Text(verbatim:preview).textSelection(.enabled)
            }
        }
        .onDisappear { preview = nil }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .foregroundStyle(palette.text.color)
        .background(palette.shade.color, in: RoundedRectangle(cornerRadius: 12))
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
              let profile, profile.available, profile.folderPaging == true,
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
    private var tickets:[FileTicket] {
        let ids = Set(workspace.state.tasks.filter { $0.chatID == chat.id }.map(\.id))
        return files.board.tickets.filter { ids.contains($0.basis.run) || $0.basis.run == turn?.id }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                DesktopSectionHeader(L10n.text("Device files"))
                Spacer()
                Button(L10n.text("Done")) { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(previewing || files.changingAccess)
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
        .interactiveDismissDisabled(previewing || files.changingAccess)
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
                DecisionLabels(lines: [workspace.workspaceHostLabel])
                targetSelection
                if let selected = profile, selected.id != workspace.deviceID {
                    remoteFolder(selected)
                } else if resolved == nil || resolved == workspace.deviceID {
                    if let own = files.board.profiles.first(where:{ $0.id == workspace.deviceID }), own.access?.pending != nil {
                        FolderHandoff(workspace:workspace, profile:own)
                    } else {
                        DeviceFolderButton(files: files, chat: live, request: nil)
                        Text(L10n.text("Share file names in this chat’s area and project. Reading or changing files requires a separate plan."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                }
                if let profile, let grant = profile.grant, grant.matches(live) {
                    Text(verbatim: grant.label + " · " + (profile.available ? L10n.text("Online") : L10n.text("Offline")))
                    if turn == nil {
                        browsing(profile)
                    }
                }
                if let turn { proposal(turn) }
                else { Text(L10n.text("Send a message to start a file plan.")) }
                if let warning = files.warning { Text(L10n.lookup(warning)).foregroundStyle(DesktopWarning()) }
                ForEach(tickets.reversed()) { FileReview(workspace:workspace,ticket:$0) }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
        .scrollBounceBehavior(.basedOnSize)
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
        } else if !target.online {
            Text(L10n.text("The target Mac is offline. Reconnect it and try again."))
        } else {
            Button(L10n.text("Request folder selection")) {
                Task { await files.change(.requestFolder, on:target, chat:chat) }
            }
            .disabled(files.changingAccess)
            Text(L10n.text("Choosing another folder replaces the shared folder on this device and cancels its unfinished plans."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
    }

    @ViewBuilder private func proposal(_ turn:DeviceTurn) -> some View {
        if turn.clarify && target == nil { Text(L10n.text("Which device should handle these files?")).desktopUIFont(.headline) }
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
                .disabled(!profile.available || previewing || loading != nil || (needsPage && visiblePage == nil)
                          || ((intent == .read || intent == .rename) && !entries.contains { !$0.directory && $0.name == source })
                          || (intent != .read && !FileAction.leaf(name)))
            }
        } else if resolved != nil && profile == nil {
            Text(L10n.text("Reconnect the selected Mac to register its capabilities."))
        }
    }
}
