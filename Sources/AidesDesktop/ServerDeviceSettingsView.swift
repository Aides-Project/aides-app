import AidesCore
import SwiftUI

struct ServerDeviceSettingsView: View {
    let workspace: Workspace
    var devicesOnly = false
    @ViewState private var renameItem: SavedWorkspace?
    @ViewState private var newName = ""
    @ViewState private var deletion: SavedWorkspace?
    @ViewState private var destructiveSwitch: RemoteConnection?

    @ViewState private var remoteAddress = ""
    @ViewState private var deviceName = ""
    @ViewState private var pairingCode = ""
    @ViewState private var showsPairing = false
    @ViewState private var checkingWorkspace = false
    @ViewState private var pendingConfirmation: RemoteConnection?
    @ViewState private var revoking: PairedDevice?

    var body: some View {
        Form {
            if devicesOnly {
                if workspace.isConnected {
                    HostResourceRequests(workspace: workspace)
                    pairedDevices
                }
                else { Text(L10n.text("Not connected")) }
            } else {
            Section {
                SettingsDetail(L10n.text("Device mode"), value: workspace.isLocalMode
                    ? L10n.text("Run on This Mac") : L10n.text("Connect to Another Device"))
                SettingsDetail(L10n.text("Server address"), value: workspace.address)
                HStack {
                    SettingsDetail(L10n.text("Connection status"), value: connectionStatus)
                    if workspace.isConnectionBusy { ProgressView().controlSize(.small) }
                }
                SettingsDetail(L10n.text("Local server"), value: L10n.lookup(workspace.localServerStatus))
                if let error = workspace.connectionError {
                    Text(L10n.error(error))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = workspace.connectionActionError {
                    Text(L10n.error(error))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                SettingsActions {
                    LocalPairingRecoveryButton(workspace: workspace)
                        .disabled(checkingWorkspace || showsPairing)
                    if !workspace.isConnected || workspace.connectionError != nil || workspace.hasPendingTransition {
                        Button(L10n.text("Retry")) { Task { await workspace.retryConnection() } }
                            .disabled(isBusy)
                    }
                    if !workspace.isLocalMode && workspace.retainedWorkspaces.isEmpty {
                        Button(L10n.text("Create local workspace")) {
                            closePairing()
                            Task { await workspace.switchToLocal() }
                        }
                            .disabled(!canSwitch)
                    }
                    if !showsPairing {
                        Button(workspace.isLocalMode ? L10n.text("Connect to Another Device") : L10n.text("Pair with a Server")) {
                            remoteAddress = workspace.isLocalMode ? "" : workspace.address
                            deviceName = workspace.deviceName
                            pairingCode = ""
                            showsPairing = true
                        }
                        .disabled(!canSwitch)
                    }
                }
                if !workspace.isLocalMode {
                    Text(L10n.text("Switching changes this connection only. The other server keeps its data and tasks."))
                        .desktopUIFont(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                DesktopSectionHeader(L10n.text("Server"))
            }
            if showsPairing { pairingSection }
            if !workspace.retainedWorkspaces.isEmpty || workspace.pendingRemoval != nil {
                Section {
                    if let pending = workspace.pendingRemoval {
                        Text(L10n.text("Deletion interrupted. Check the original folder before trying again."))
                        retainedRow(pending, pending:true)
                    }
                    ForEach(workspace.retainedWorkspaces) { item in retainedRow(item,pending:false) }
                    if !workspace.isLocalMode {
                        Button(L10n.text("Create local workspace")) { Task { await workspace.switchToLocal() } }
                    }
                } header: { DesktopSectionHeader(L10n.text("Saved on this Mac")) }
                .disabled(!canSwitch)
            }
            }
        }
        .formStyle(.grouped)
        .preference(key: SettingsDraftKey.self, value: showsPairing && (
            !pairingCode.isEmpty || deviceName != workspace.deviceName ||
            remoteAddress != (workspace.isLocalMode ? "" : workspace.address)
        ))
        .sheet(item:$pendingConfirmation) { remote in
            if let item = remote.local {
                WorkspaceChoiceView(item:item,target:remote.address) { choice in
                    pendingConfirmation = nil
                    if choice == .keep { Task { await switchToRemote(remote,choice:.keep) } }
                    if case .delete = choice { destructiveSwitch = remote; deletion = item }
                }
            }
        }
        .alert(L10n.text("Rename"),isPresented: Binding(get:{ renameItem != nil },set:{ if !$0 { renameItem = nil } }),presenting:renameItem) { item in
            TextField(L10n.text("Name"),text:$newName)
            Button(L10n.text("Cancel"),role:.cancel) {}
            Button(L10n.text("Save")) { Task { await workspace.rename(item,to:newName) } }
        }
        .alert(L10n.text("Permanently delete the local workspace?"),isPresented: Binding(
            get:{ deletion != nil },set:{ if !$0 { deletion = nil } }),presenting:deletion) { item in
            Button(L10n.text("Cancel"),role:.cancel) { destructiveSwitch = nil }.keyboardShortcut(.defaultAction)
            Button(L10n.text("Permanently delete"),role:.destructive) {
                let remote = destructiveSwitch
                destructiveSwitch = nil
                Task {
                    if let remote { await switchToRemote(remote,choice:.delete(item.identity)) }
                    else { await workspace.removeRetained(item) }
                }
            }
        } message: { item in
            Text(verbatim:item.name + " · " + item.id.uuidString + "\n" + item.identity.path + "\n" + L10n.text("This permanently deletes chats, projects, documents, memories, components, credentials and schedules. External files and shared models are kept."))
        }
        .confirmationDialog(L10n.text("Revoke this device?"), isPresented: Binding(
            get: { revoking != nil },
            set: { if !$0 { revoking = nil } }
        ), presenting: revoking) { device in
            Button(L10n.text("Revoke \(workspace.deviceLabel(device.id))"), role: .destructive) {
                Task { await workspace.revokeDevice(device.id) }
            }
        } message: { device in
            Text(L10n.text("\(workspace.deviceLabel(device.id)) will need a new pairing code to reconnect."))
        }
    }

    private var isBusy: Bool { workspace.isWorking || workspace.isConnectionBusy || checkingWorkspace }
    private var canSwitch: Bool { !isBusy && !workspace.hasPendingTransition }

    private var connectionStatus: String {
        if checkingWorkspace { return L10n.text("Checking the local workspace…") }
        if workspace.isConnectionBusy { return L10n.text("Connecting to the workspace…") }
        if workspace.isConnected && workspace.connectionError == nil { return L10n.text("Connected") }
        return L10n.text("Not connected")
    }

    private var pairingSection: some View {
        Section {
            SettingsField(L10n.text("Server address")) {
                TextField("https://server.example.net", text: $remoteAddress).labelsHidden().multilineTextAlignment(.leading).desktopInput()
            }
            SettingsField(L10n.text("Device name")) {
                TextField("Mac", text: $deviceName).labelsHidden().multilineTextAlignment(.leading).desktopInput()
            }
            SettingsField(L10n.text("Pairing code")) {
                SecureField(L10n.text("Pairing code"), text: $pairingCode).labelsHidden().multilineTextAlignment(.leading).desktopInput()
            }
            Text(L10n.text("Create a pairing code in Devices on a Mac already connected to that server."))
                .desktopUIFont(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SettingsActions {
                Button(L10n.text("Cancel")) { closePairing() }
                Button(L10n.text("Pair device")) {
                    let connection = RemoteConnection(address: remoteAddress.trimmed, code: pairingCode.trimmed, name: deviceName.trimmed)
                    Task { await requestRemoteSwitch(connection) }
                }
                .buttonStyle(.desktopFlatProminent)
                .disabled(remoteAddress.trimmed.isEmpty || pairingCode.trimmed.isEmpty)
            }
        } header: {
            DesktopSectionHeader(L10n.text("Pair with a Server"))
        }
        .disabled(!canSwitch)
    }

    private var pairedDevices: some View {
        Section {
            DeviceControls(workspace:workspace)
            ForEach(workspace.state.devices) { device in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim:workspace.deviceLabel(device.id)).desktopUIFont(.body, weight: .medium)
                        if let profile = workspace.files.board.profiles.first(where:{ $0.id == device.id }) {
                            Text(verbatim:(profile.description?.platform?.rawValue ?? L10n.text("Unknown")) + " · " + (profile.enabled ? L10n.text("Device files") : L10n.text("Off")) +
                                " · " + (abs(profile.lastSeen.timeIntervalSinceNow) < 30 ? L10n.text("Online") : L10n.text("Offline")))
                                .desktopUIFont(.caption).foregroundStyle(.secondary)
                            Text(verbatim:profile.lastSeen.formatted()).desktopUIFont(.caption).foregroundStyle(.secondary)
                            if let grant = profile.grant { Label(grant.label,systemImage:"folder") }
                        } else { Text(L10n.text("Unknown")).desktopUIFont(.caption) }
                    }
                    Spacer()
                    Button(L10n.text("Revoke"), role: .destructive) { revoking = device }
                }
                .padding(.vertical, 3)
            }
            Button(L10n.text("Create pairing code")) { Task { await workspace.createInvite() } }
            if let code = workspace.newInvite {
                SettingsField(L10n.text("One-time code")) {
                    Text(code)
                        .desktopUIFont(.body, design: .monospaced)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityValue(code)
                }
            }
        } header: {
            DesktopSectionHeader(L10n.text("Paired devices"))
        }
        .disabled(!canSwitch || workspace.connectionError != nil)
    }

    private func retainedRow(_ item:SavedWorkspace,pending:Bool) -> some View {
        VStack(alignment:.leading,spacing:6) {
            Text(verbatim:item.name).desktopUIFont(.body,weight:.medium)
            Text(verbatim:item.owner + " · " + item.lastUsed.formatted()).desktopUIFont(.caption).foregroundStyle(.secondary)
            Text(verbatim:item.identity.path).desktopUIFont(.caption).textSelection(.enabled)
            HStack {
                if !workspace.isLocalMode && !pending {
                    Button(L10n.text("Restore")) { Task { await workspace.switchToLocal(item) } }
                }
                Menu(L10n.text("More")) {
                    if !pending { Button(L10n.text("Rename")) { newName = item.name; renameItem = item } }
                    Button(L10n.text("Permanently delete"),role:.destructive) { destructiveSwitch = nil; deletion = item }
                }.fixedSize()
            }
        }
    }

    private func requestRemoteSwitch(_ connection: RemoteConnection) async {
        guard canSwitch else { return }
        if workspace.isLocalMode {
            var selected = connection
            guard let item = workspace.localWorkspace else { return }
            selected.local = item
            pendingConfirmation = selected
            return
        }
        await switchToRemote(connection,choice:.keep)
    }

    private func switchToRemote(_ connection: RemoteConnection, choice: WorkspaceChoice) async {
        await workspace.switchToRemote(address: connection.address, code: connection.code, name: connection.name, choice:choice)
        if workspace.isConnected && !workspace.isLocalMode &&
            workspace.connectionError == nil && workspace.connectionActionError == nil {
            closePairing()
        }
    }

    private func closePairing() {
        showsPairing = false
        pairingCode = ""
    }
}

private struct RemoteConnection: Identifiable {
    let id = UUID()
    var local: SavedWorkspace?
    let address: String
    let code: String
    let name: String
}

#if DEBUG
#Preview("Devices") {
    WorkspaceCanvas(settings: .devices)
        .allowsHitTesting(false)
}
#endif
