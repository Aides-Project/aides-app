import AidesCore
import SwiftUI

extension Date {
    var deviceTimestamp: String {
        formatted(.dateTime.year().month().day().hour().minute().locale(L10n.locale))
    }
}

private struct DeviceNameLabel: View {
    let title: String
    let symbol: String

    var body: some View {
        Label {
            Text(verbatim: title)
        } icon: {
            Image(systemName: symbol)
                .fontWeight(.regular)
                .frame(width: 22)
                .accessibilityHidden(true)
        }
    }
}

struct ServerDeviceSettingsView: View {
    let workspace: Workspace
    var devicesOnly = false

    var body: some View {
        Form {
            if devicesOnly {
                if ChatSession(workspace) != nil {
                    PairedDeviceSettings(workspace: workspace)
                    HostResourceRequests(workspace: workspace)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(L10n.text("Not connected"), systemImage: "wifi.slash")
                        if workspace.localRecovery != nil {
                            LocalPairingRecoveryButton(workspace: workspace)
                        } else {
                            Button(L10n.text("Retry")) { Task { await workspace.retryConnection() } }
                                .disabled(workspace.isConnectionBusy || workspace.isWorking)
                        }
                    }
                }
            } else {
                ServerSettings(workspace: workspace)
            }
        }
        .formStyle(.desktopSettings)
        .desktopUIFont(.body)
        .accessibilityIdentifier(devicesOnly ? "settings-devices" : "settings-server")
    }
}

/// A review pins the submitting lease, normalized destination and exact
/// on-disk identity. No pairing code is copied into the review or history.
struct WorkspaceSwitchReview: Identifiable {
    let id = UUID()
    let item: SavedWorkspace
    let address: String
    let revision: Int

    func allows(_ choice: WorkspaceChoice, current: SavedWorkspace?, address: String, revision: Int) -> Bool {
        guard self.revision == revision, self.address == address, item == current else { return false }
        if case .delete(let identity) = choice { return identity == item.identity }
        return true
    }
}

enum ServerSettingsInput {
    static func validName(_ name: String) -> Bool {
        (1...80).contains(name.trimmed.count) && name.trimmed.utf8.count <= 320 && !name.trimmed.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }
    }

    static func destination(_ address: String) -> String? {
        guard let endpoint = try? ServerEndpoint(address), !endpoint.isLoopback else { return nil }
        return endpoint.url.absoluteString
    }
}

private struct ServerSettings: View {
    let workspace: Workspace
    @ViewState private var renameItem: SavedWorkspace?
    @ViewState private var newName = ""
    @ViewState private var deletion: SavedWorkspace?
    @ViewState private var remoteAddress = ""
    @ViewState private var deviceName = ""
    @ViewState private var pairingCode = ""
    @ViewState private var showsPairing = false
    @ViewState private var submitting = false
    @ViewState private var review: WorkspaceSwitchReview?
    @ViewState private var reviewSize: CGSize?
    @ViewState private var changed = false

    private var startingAddress: String { workspace.isLocalMode ? "" : workspace.address }
    private var busy: Bool { submitting || workspace.isWorking || workspace.isConnectionBusy }
    private var canEdit: Bool { !busy && !workspace.hasPendingTransition }
    private var canSwitch: Bool { canEdit && workspace.pendingRemoval == nil && renameItem == nil }
    private var dirty: Bool {
        if let renameItem { return newName != renameItem.name }
        return showsPairing && (!pairingCode.isEmpty || deviceName != workspace.deviceName || remoteAddress != startingAddress)
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                status
                if let error = workspace.connectionError { warning(L10n.error(error)) }
                if let error = workspace.connectionActionError, error != workspace.connectionError { warning(L10n.error(error)) }
                if changed { warning(L10n.text("The local workspace changed. Check the current workspace and try again.")) }
                serverActions
            }
        } header: { DesktopSectionHeader(L10n.text("Server")) }
        .preference(key: SettingsDraftKey.self, value: dirty)
        .preference(key: SettingsBusyKey.self, value: submitting || review != nil || deletion != nil)
        .sheet(item: $review) { request in
            WorkspaceChoiceView(item: request.item, target: request.address) { choice in
                guard review?.id == request.id else { return }
                review = nil
                if let choice { pair(choice: choice, reviewed: request) }
            }
            .managementSheetSize(reviewSize)
        }
        .onChange(of: workspace.connectionRevision) {
            review = nil
            deletion = nil
            // Retain non-secret fields on a same-workspace reconnect.
            pairingCode = ""
        }
        if showsPairing { pairing }
        if !workspace.retainedWorkspaces.isEmpty || workspace.pendingRemoval != nil { retained }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            .fixedSize(horizontal: false, vertical: true)
    }

    private var serverTitle: String {
        if workspace.isLocalMode { return workspace.localWorkspace?.name ?? L10n.text("Run on This Mac") }
        guard ChatSession(workspace) != nil, let host = workspace.files.board.host else {
            return URL(string: workspace.address)?.host ?? L10n.text("Paired workspace")
        }
        return workspace.deviceLabel(host, includeHost: false)
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsPairLayout {
                DeviceNameLabel(title: serverTitle, symbol: workspace.serverDeviceSymbol)
                    .desktopUIFont(.body, weight: .medium)
                Group {
                    if workspace.isConnectionBusy {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(L10n.text("Connecting to the workspace…"))
                        }
                    } else if ChatSession(workspace) != nil {
                        Label(L10n.text("Connected"), systemImage: "checkmark.circle")
                    } else {
                        Label(L10n.text("Not connected"), systemImage: "wifi.slash")
                    }
                }
                .desktopUIFont(.callout)
            }
            if ChatSession(workspace) != nil, workspace.files.board.host == nil {
                Text(L10n.text("Workspace host pending verification"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            DisclosureGroup(ccText("Connection details", "连接详情")) {
                VStack(alignment: .leading, spacing: 6) {
                    SettingsDetail(L10n.text("Server address"), value: workspace.address)
                    if ChatSession(workspace) != nil, let host = workspace.files.board.host {
                        SettingsDetail(L10n.text("Workspace host"), value: workspace.deviceLabel(host, includeHost: false))
                    }
                    Text(verbatim: L10n.lookup(workspace.localServerStatus))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("server-status")
    }

    @ViewBuilder private var serverActions: some View {
        if !showsPairing {
            SettingsActions {
                LocalPairingRecoveryButton(workspace: workspace)
                    .disabled(!canSwitch)
                if workspace.hasPendingTransition ||
                    (workspace.localRecovery == nil && (!workspace.isConnected || workspace.connectionError != nil)) {
                    Button(L10n.text("Retry")) { run { await workspace.retryConnection() } }
                        .disabled(busy || renameItem != nil)
                        .accessibilityIdentifier("server-retry")
                }
                Button(workspace.isLocalMode ? L10n.text("Connect to Another Device") : L10n.text("Pair with a Server")) {
                    remoteAddress = startingAddress
                    deviceName = workspace.deviceName
                    pairingCode = ""
                    changed = false
                    showsPairing = true
                }
                .disabled(!canSwitch)
                .accessibilityIdentifier("server-start-pairing")
                if !workspace.isLocalMode {
                    Button(L10n.text("Create local workspace")) { run { await workspace.switchToLocal() } }
                        .disabled(!canSwitch)
                }
            }
        }
        if !workspace.isLocalMode {
            Text(L10n.text("Switching changes this connection only. The other server keeps its data and tasks."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var pairing: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                DesktopEditableField(L10n.text("Server address"), text: $remoteAddress, placeholder: "https://server.example.net")
                    .accessibilityIdentifier("server-pair-address")
                if !remoteAddress.trimmed.isEmpty && ServerSettingsInput.destination(remoteAddress) == nil {
                    warning(L10n.text("Enter the HTTPS address of another server without a path or credentials."))
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                DesktopEditableField(L10n.text("Device name"), text: $deviceName, placeholder: "Mac")
                    .accessibilityIdentifier("server-pair-name")
                if !ServerSettingsInput.validName(deviceName) {
                    warning(L10n.text("Enter a name of 1–80 characters on one line."))
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                DesktopEditableField(L10n.text("Pairing code"), text: $pairingCode, secure: true)
                    .id(workspace.connectionRevision)
                    .privacySensitive()
                    .accessibilityIdentifier("server-pair-code")
                Text(L10n.text("Create a pairing code in Devices on a Mac already connected to that server."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            }
            SettingsActions {
                Button(L10n.text("Cancel")) { closePairing() }
                Button(L10n.text("Pair device")) {
                    guard let address = ServerSettingsInput.destination(remoteAddress) else { return }
                    changed = false
                    if workspace.isLocalMode {
                        guard let item = workspace.localWorkspace else { changed = true; return }
                        let available = ManagementLayout.preferred(NSApp?.keyWindow)
                        reviewSize = CGSize(width: min(500, available.width), height: min(414, available.height))
                        review = WorkspaceSwitchReview(item: item, address: address, revision: workspace.connectionRevision)
                    } else {
                        pair(choice: .keep, reviewed: nil)
                    }
                }
                .buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("server-submit-pairing")
                .disabled(!canSwitch || !ServerSettingsInput.validName(deviceName) ||
                          ServerSettingsInput.destination(remoteAddress) == nil || pairingCode.trimmed.isEmpty)
            }
        } header: { DesktopSectionHeader(L10n.text("Pair with a Server")) }
        .disabled(busy)
    }

    private func pair(choice: WorkspaceChoice, reviewed: WorkspaceSwitchReview?) {
        guard canSwitch, showsPairing, let address = ServerSettingsInput.destination(remoteAddress),
              ServerSettingsInput.validName(deviceName), !pairingCode.trimmed.isEmpty else { return }
        let revision = workspace.connectionRevision
        let code = pairingCode.trimmed
        let name = deviceName.trimmed
        run {
            guard revision == workspace.connectionRevision,
                  workspace.isLocalMode == (reviewed != nil),
                  reviewed?.allows(choice, current: workspace.localWorkspace, address: address, revision: revision) ??
                    (choice == .keep) else { changed = true; return }
            await workspace.switchToRemote(address: address, code: code, name: name, choice: choice)
            if workspace.isConnected && !workspace.isLocalMode && workspace.connectionError == nil &&
                workspace.connectionActionError == nil && workspace.address == address {
                closePairing()
            }
        }
    }

    private func closePairing() {
        showsPairing = false
        pairingCode = ""
        remoteAddress = ""
        deviceName = ""
        changed = false
    }

    private var retained: some View {
        Section {
            if let item = workspace.pendingRemoval {
                VStack(alignment: .leading, spacing: 6) {
                    warning(L10n.text("Deletion interrupted. Check the original folder before trying again."))
                    retainedRow(item, pending: true)
                }
            }
            ForEach(workspace.retainedWorkspaces) { item in
                retainedRow(item, pending: false)
                    .disabled(workspace.pendingRemoval != nil || (renameItem != nil && renameItem?.id != item.id))
            }
        } header: { DesktopSectionHeader(L10n.text("Saved on this Mac")) }
        .disabled(!canEdit || showsPairing)
        .alert(L10n.text("Permanently delete the local workspace?"), isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { item in
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button(L10n.text("Permanently delete"), role: .destructive) {
                run {
                    guard workspace.pendingRemoval.map({ $0 == item }) ?? workspace.retainedWorkspaces.contains(item)
                    else { changed = true; return }
                    await workspace.removeRetained(item)
                }
            }
        } message: { item in Text(verbatim: item.deletionSummary) }
    }

    private func retainedRow(_ item: SavedWorkspace, pending: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if pending {
                Text(verbatim: item.name).desktopUIFont(.body)
            } else {
                DesktopEditableField(L10n.text("Name"), text: Binding(
                    get: { renameItem?.id == item.id ? newName : item.name },
                    set: { if renameItem?.id == item.id { newName = $0 } }
                ), onBegin: {
                    guard renameItem == nil else { return }
                    newName = item.name
                    renameItem = item
                }, onRevert: { [previousItem = renameItem, previousName = newName] in
                    guard renameItem?.id == item.id else { return }
                    renameItem = previousItem
                    newName = previousName
                })
                .accessibilityIdentifier(renameItem?.id == item.id ? "server-rename-input" :
                    "server-rename-" + item.id.uuidString)
            }
            SettingsPairLayout {
                Text(verbatim: item.owner)
                Text(verbatim: ccText("Last used ", "上次使用 ") + item.lastUsed.deviceTimestamp)
            }
            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            DisclosureGroup(ccText("Workspace location", "工作区位置")) {
                Text(verbatim: item.identity.path).desktopUIFont(.caption).textSelection(.enabled)
            }
            if let original = renameItem, original.id == item.id {
                if original != item { warning(L10n.text("The local workspace changed. Check the current workspace and try again.")) }
                else if !ServerSettingsInput.validName(newName) { warning(L10n.text("Enter a name of 1–80 characters on one line.")) }
                SettingsActions {
                    Button(L10n.text("Cancel")) { renameItem = nil }
                    Button(L10n.text("Save")) { saveName(original) }
                        .buttonStyle(.desktopFlatProminent)
                        .accessibilityIdentifier("server-rename-save")
                        .disabled(original != item || !ServerSettingsInput.validName(newName) || newName.trimmed == item.name)
                }
            } else {
                SettingsActions {
                    if !workspace.isLocalMode && !pending {
                        Button(ccText("Restore and switch", "恢复并切换")) {
                            run {
                                guard workspace.retainedWorkspaces.contains(item) else { changed = true; return }
                                await workspace.switchToLocal(item)
                            }
                        }
                    }
                    Button(L10n.text("Permanently delete"), role: .destructive) { deletion = item }
                        .accessibilityIdentifier("server-delete-" + item.id.uuidString)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func saveName(_ item: SavedWorkspace) {
        let name = newName.trimmed
        guard ServerSettingsInput.validName(name), item.name != name else { return }
        run {
            guard workspace.retainedWorkspaces.contains(item) else { changed = true; return }
            await workspace.rename(item, to: name)
            if workspace.retainedWorkspaces.contains(where: { $0.identity == item.identity && $0.name == name }) {
                renameItem = nil
            }
        }
    }

    private func run(_ action: @escaping @MainActor () async -> Void) {
        guard !busy else { return }
        submitting = true
        changed = false
        Task {
            defer { submitting = false }
            await action()
        }
    }
}

struct DeviceRevocation {
    let target: UUID
    let label: String
    let session: ChatSession
    let requiresOwnerRecovery: Bool

    @MainActor init?(_ device: PairedDevice, in workspace: Workspace) {
        guard let session = ChatSession(workspace),
              workspace.state.devices.contains(where: { $0.id == device.id }) else { return nil }
        self.session = session
        requiresOwnerRecovery = workspace.isLocalMode && device.id == workspace.deviceID
        target = device.id
        label = workspace.deviceLabel(device.id)
    }

    var consequence: String {
        requiresOwnerRecovery
            ? L10n.text("The workspace owner must explicitly recover access for this Mac. Retry cannot restore pairing.")
            : L10n.text("\(label) will need a new pairing code to reconnect.")
    }

    @MainActor func isCurrent(in workspace: Workspace) -> Bool {
        session == ChatSession(workspace) && workspace.state.devices.contains(where: { $0.id == target }) &&
            label == workspace.deviceLabel(target)
    }
}

private struct PairedDeviceSettings: View {
    let workspace: Workspace
    private struct PairingCode: Identifiable {
        let id = UUID()
        let value: String
        let hideAt: Date
    }
    @ViewState private var revoking: DeviceRevocation?
    @ViewState private var submitting = false
    @ViewState private var invite: PairingCode?
    @ViewState private var changed = false
    @ViewState private var aliasDirty = false
    @ViewState private var aliasBusy = false

    private var busy: Bool { submitting || workspace.files.changingAccess || aliasBusy }
    private var blocked: Bool { busy || workspace.isWorking || workspace.isConnectionBusy }

    var body: some View {
        Section {
            if let invite {
                VStack(alignment: .leading, spacing: 6) {
                    SettingsField(L10n.text("One-time code")) {
                        Text(verbatim: invite.value)
                            .desktopUIFont(.body, design: .monospaced)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .accessibilityValue(invite.value)
                            .privacySensitive()
                    }
                    Text(L10n.text("Enter this code only on your other device. It grants workspace access and expires in 10 minutes."))
                    Text(ccText("Hiding the code does not invalidate it.", "隐藏配对码不会使其失效。"))
                        .foregroundStyle(DesktopSecondary())
                }
                .desktopUIFont(.callout)
            }
            if changed {
                Text(L10n.text("The paired device changed. Check the list before revoking access."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            if let warning = workspace.files.warning {
                Text(L10n.lookup(warning)).foregroundStyle(DesktopWarning())
            }
            if workspace.files.board.aliases == nil, !workspace.files.board.profiles.isEmpty {
                Text(L10n.text("Update the workspace server to edit device aliases."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            ForEach(workspace.state.devices) { device in
                row(device)
            }
            .onPreferenceChange(SettingsDraftKey.self) { aliasDirty = $0 }
            .onPreferenceChange(SettingsBusyKey.self) { aliasBusy = $0 }
        } header: {
            SettingsPairLayout(labelWidthLimit: 200) {
                VStack(alignment: .leading, spacing: 3) {
                    DesktopSectionHeader(L10n.text("Paired devices"))
                    if invite == nil {
                        Text(ccText("A code grants workspace access. It expires in 10 minutes.",
                                    "配对码可授予工作区访问权限，10 分钟后失效。"))
                            .desktopUIFont(.callout, weight: .regular).foregroundStyle(DesktopSecondary())
                    }
                }
                if invite == nil {
                    Button(L10n.text("Create pairing code")) { createCode() }
                        .buttonStyle(.desktopFlatProminent)
                        .accessibilityIdentifier("devices-create-code")
                } else {
                    Button(L10n.text("Hide pairing code")) { invite = nil }
                        .accessibilityIdentifier("devices-hide-code")
                }
            }
        }
        .disabled(blocked)
        .preference(key: SettingsBusyKey.self, value: busy || revoking != nil)
        .onChange(of: workspace.connectionRevision) { invite = nil; revoking = nil }
        .onChange(of: workspace.state.devices.map(\.id)) { invite = nil }
        .onDisappear { invite = nil }
        .task(id: invite?.id) {
            guard let shown = invite else { return }
            do { try await Task.sleep(for: .seconds(max(0, shown.hideAt.timeIntervalSinceNow))) } catch { return }
            if invite?.id == shown.id { invite = nil }
        }
        .confirmationDialog(L10n.text("Revoke this device?"), isPresented: Binding(
            get: { revoking != nil }, set: { if !$0 { revoking = nil } }
        ), titleVisibility: .visible, presenting: revoking) { review in
            Button(L10n.text("Revoke \(review.label)"), role: .destructive) { revoke(review) }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { review in
            Text(verbatim: review.consequence + "\n" +
                 L10n.text("This stops access through that device. Workspace accounts and saved data stay in place."))
        }
    }

    private func row(_ device: PairedDevice) -> some View {
        let name = workspace.deviceLabel(device.id)
        let profile = workspace.files.board.profiles.first(where: { $0.id == device.id })
        return VStack(alignment: .leading, spacing: 6) {
            SettingsPairLayout {
                VStack(alignment: .leading, spacing: 4) {
                    DeviceNameLabel(title: name, symbol: workspace.deviceSymbol(device.id))
                    DeviceRegistrationStatus(workspace: workspace, device: device.id)
                }
                Button(L10n.text("Unpair device"), role: .destructive) {
                    changed = false
                    revoking = DeviceRevocation(device, in: workspace)
                }
                .disabled(aliasDirty)
                .accessibilityLabel(L10n.text("Unpair device") + " · " + name)
                .accessibilityIdentifier("devices-revoke-" + device.id.uuidString)
            }
            if let alias = workspace.files.board.aliases?.first(where: { $0.id == device.id }) {
                DeviceAliasEditor(files: workspace.files, current: alias)
                    .id(alias.id)
            }
            if let profile {
                DeviceFolderSettings(workspace: workspace, profile: profile)
                DisclosureGroup(ccText("Device details", "设备详情")) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let family = profile.description?.family {
                            Text(verbatim: family.rawValue)
                        }
                        if let platform = profile.description?.platform {
                            Text(verbatim: platform.rawValue)
                        }
                        Text(L10n.text("Last seen \(profile.lastSeen.deviceTimestamp)"))
                        if profile.verifiedHost == true && workspace.presence(of: device.id) != .unknown {
                            Text(L10n.text("Local proof verified"))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 3)
    }

    private func createCode() {
        guard !blocked, let session = ChatSession(workspace) else { return }
        invite = nil
        submitting = true
        Task {
            defer { submitting = false }
            guard ChatSession(workspace) == session, !workspace.isWorking else { return }
            workspace.newInvite = nil
            let hideAt = Date.now.addingTimeInterval(600)
            await workspace.createInvite()
            guard ChatSession(workspace) == session else { return }
            invite = workspace.newInvite.map { PairingCode(value: $0, hideAt: hideAt) }
            workspace.newInvite = nil
        }
    }

    private func revoke(_ review: DeviceRevocation) {
        guard !blocked, !aliasDirty else { return }
        submitting = true
        Task {
            defer { submitting = false }
            guard review.isCurrent(in: workspace), !aliasDirty else { changed = true; return }
            await workspace.revokeDevice(review.target)
        }
    }
}

#if DEBUG
#Preview("Devices") {
    WorkspaceCanvas(settings: .devices)
        .allowsHitTesting(false)
}
#endif
