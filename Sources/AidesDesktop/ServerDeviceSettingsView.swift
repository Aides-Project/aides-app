import AidesCore
import SwiftUI

struct ServerDeviceSettingsView: View {
    let workspace: Workspace

    @ViewState private var remoteAddress = ""
    @ViewState private var deviceName = ""
    @ViewState private var pairingCode = ""
    @ViewState private var showsPairing = false
    @ViewState private var checkingWorkspace = false
    @ViewState private var pendingConfirmation: RemoteConnection?
    @ViewState private var revoking: PairedDevice?

    var body: some View {
        Form {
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
                    if !workspace.isConnected || workspace.connectionError != nil || workspace.hasPendingTransition {
                        Button(L10n.text("Retry")) { Task { await workspace.retryConnection() } }
                            .disabled(isBusy)
                    }
                    if !workspace.isLocalMode {
                        Button(L10n.text("Run on This Mac")) {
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
                    Text(L10n.text("Switching clears this Mac’s saved connection and local workspace data. The remote server keeps its data and tasks."))
                        .desktopUIFont(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                DesktopSectionHeader(L10n.text("Server"))
            }
            if showsPairing { pairingSection }
            if workspace.isConnected { pairedDevices }
        }
        .formStyle(.grouped)
        .preference(key: SettingsDraftKey.self, value: showsPairing && (
            !pairingCode.isEmpty || deviceName != workspace.deviceName ||
            remoteAddress != (workspace.isLocalMode ? "" : workspace.address)
        ))
        .alert(L10n.text("Permanently delete the local workspace?"), isPresented: Binding(
            get: { pendingConfirmation != nil },
            set: { if !$0 { pendingConfirmation = nil } }
        ), presenting: pendingConfirmation) { connection in
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(L10n.text("Switch and Delete Local Workspace"), role: .destructive) {
                Task { await switchToRemote(connection, confirmed: true) }
            }
        } message: { _ in
            Text(L10n.text("After the remote server is verified, Aides permanently deletes this Mac’s local chats, tasks and schedules, projects and Aides-managed project files, memories, profile, model and tool settings, credentials and authorizations. Linked folders and files outside the workspace are kept."))
        }
        .confirmationDialog(L10n.text("Revoke this device?"), isPresented: Binding(
            get: { revoking != nil },
            set: { if !$0 { revoking = nil } }
        ), presenting: revoking) { device in
            Button(L10n.text("Revoke \(device.name)"), role: .destructive) {
                Task { await workspace.revokeDevice(device.id) }
            }
        } message: { device in
            Text(L10n.text("\(device.name) will need a new pairing code to reconnect."))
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
            Text(L10n.text("Create a pairing code in Server & Devices on a Mac already connected to that server."))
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
            ForEach(workspace.state.devices) { device in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(device.name).desktopUIFont(.body, weight: .medium)
                        Text(device.id == workspace.deviceID ? L10n.text("This Mac") :
                            device.createdAt.formatted(.dateTime.year().month(.abbreviated).day().locale(L10n.locale)))
                            .desktopUIFont(.caption).foregroundStyle(.secondary)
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

    private func requestRemoteSwitch(_ connection: RemoteConnection) async {
        guard canSwitch else { return }
        if workspace.isLocalMode {
            checkingWorkspace = true
            let requiresConfirmation = await workspace.localWorkspaceRequiresConfirmation()
            checkingWorkspace = false
            guard let requiresConfirmation else { return }
            if requiresConfirmation {
                pendingConfirmation = connection
                return
            }
        }
        await switchToRemote(connection, confirmed: false)
    }

    private func switchToRemote(_ connection: RemoteConnection, confirmed: Bool) async {
        await workspace.switchToRemote(address: connection.address, code: connection.code, name: connection.name, confirmed: confirmed)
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

private struct RemoteConnection {
    let address: String
    let code: String
    let name: String
}

#if DEBUG
#Preview("Server & Devices") {
    WorkspaceCanvas(settings: .devices)
        .allowsHitTesting(false)
}
#endif
