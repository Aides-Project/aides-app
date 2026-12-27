import AidesCore
import SwiftUI

/// One recovery page in the current settings history. A credential step
/// replaces it temporarily. Always reread the identity when returning.
struct AccountRecoverySheet: View {
    let workspace: Workspace
    let client: ComponentClient
    let target: AccountRecoveryTarget
    var finish: (() -> Void)?
    var presentEditor: ((AccountEditorSession) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @ViewState private var snapshot: AccountRecoveryTarget.Snapshot?
    @ViewState private var refresh = UUID()
    @ViewState private var loading = true
    @ViewState private var checking = false
    @ViewState private var presenting = false
    @ViewState private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DesktopSectionHeader(L10n.text("Reauthorize this account"))
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if loading {
                        ProgressView().controlSize(.small)
                    } else if let failure {
                        Text(failure).foregroundStyle(DesktopWarning())
                    } else if let snapshot {
                        DesktopSettingsGroup { overview(snapshot) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Reload"), action: reload)
                    .disabled(client.busy || loading || checking)
                    .accessibilityIdentifier("account-recovery-reload")
                Button(L10n.text("Back to account")) {
                    if let finish { finish() } else { dismiss() }
                }
                    .disabled(checking || presenting || client.busy)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("account-recovery-close")
            }
        }
        .desktopUIFont(.body)
        .buttonStyle(.desktopFlat)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preference(key: SettingsBusyKey.self, value: checking || presenting || client.busy)
        .onChange(of: workspace.files.board.accessSequence) {
            if !checking && !presenting && !client.busy { reload() }
        }
        .task(id: refresh) { await load() }
        .onChange(of: workspace.state.revision) {
            // A remote change can hide a connection. Keep a child confirmation
            // pinned to its original revision until it finishes or is canceled.
            if !checking && !presenting && !client.busy { reload() }
        }
    }

    @ViewBuilder private func overview(_ value: AccountRecoveryTarget.Snapshot) -> some View {
        let account = value.account
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: value.accountTitle ?? account.name).desktopUIFont(.body, weight: .medium)
            Text(verbatim: workspace.accountDevices).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if account.paused {
                Text(L10n.text("Resume this account in account details before signing in again."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            } else if account.connections.isEmpty {
                Text(L10n.text("This account has no connections.")).foregroundStyle(DesktopSecondary())
            } else if account.provider == "Nextcloud" {
                Text(ccText("Reconnect each source separately, then select its resources in each Area.",
                            "请分别重新连接每个来源，再到各领域选择对应资源。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            } else {
                Text(L10n.text("Sign in to each connection separately. Review its previous access before restoring any bindings."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
        ForEach(account.connections) { row in
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: row.reviewLabel(in: account.connections)).desktopUIFont(.body, weight: .medium)
                if let purpose = row.purpose(in: client.installations) {
                    Text(verbatim: purpose).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                Text(row.accessLabel).desktopUIFont(.callout)
                if !row.scopes.isEmpty {
                    SettingsDetail(row.scopeTitle, value: row.scopeSummary(row.scopes))
                }
                switch value.availability(for: row) {
                case .custodyUnavailable:
                    Text(L10n.text("The server cannot verify this connection. Reopen the original workspace on its server. Removing a device does not transfer credentials."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                case .accountPaused:
                    if row.paused { Text(L10n.text("Also paused individually.")).desktopUIFont(.callout) }
                case .connectionPaused:
                    Text(L10n.text("Resume this connection in account details before signing in again."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                case .missingComponent:
                    Text(L10n.text("The original component is unavailable. Check its installation and reload."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                case .unverified:
                    Text(L10n.text("This connection cannot verify the original identity. Manage it separately in account details."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                case .signIn, .review:
                    AccountRecoveryControls(workspace: workspace, client: client, workspaceID: target.workspace,
                                            revision: value.revision, account: account, connection: row,
                                            completion: reload, presentEditor: presentEditor, impactInProgress: $checking,
                                            flowPresented: { presenting = $0 }, accountTitle: value.accountTitle ?? account.name)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("account-recovery-row-" + row.id.uuidString)
        }
    }

    private func reload() {
        presenting = false
        loading = true
        refresh = UUID()
    }

    private func load() async {
        let ticket = refresh
        defer { if ticket == refresh { loading = false } }
        do {
            let value = try await target.load(using: client)
            guard !Task.isCancelled, ticket == refresh else { return }
            snapshot = value
            failure = value == nil ? L10n.text("This account or connection is no longer available.") : nil
        } catch {
            guard !Task.isCancelled, ticket == refresh else { return }
            snapshot = nil
            failure = L10n.text("Could not check account access. Reload to confirm the workspace and permissions.")
        }
    }
}
