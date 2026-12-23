import AidesCore
import SwiftUI

/// Keep the sheet mounted while a child signs in. A successful login changes
/// the catalog revision. Reload this identity before offering any next action.
struct AccountRecoverySheet: View {
    let workspace: Workspace
    let client: ComponentClient
    let target: AccountRecoveryTarget

    @Environment(\.dismiss) private var dismiss
    @ViewState private var snapshot: AccountRecoveryTarget.Snapshot?
    @ViewState private var refresh = UUID()
    @ViewState private var loading = true
    @ViewState private var checking = false
    @ViewState private var presenting = false
    @ViewState private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("Reauthorize this account"))
                .desktopUIFont(.title3, weight: .semibold).accessibilityAddTraits(.isHeader)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if loading {
                        ProgressView().controlSize(.small)
                    } else if let failure {
                        Text(failure).foregroundStyle(DesktopWarning())
                    } else if let snapshot {
                        overview(snapshot)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button(L10n.text("Reload"), action: reload)
                    .disabled(client.busy || loading || checking)
                    .accessibilityIdentifier("account-recovery-reload")
                Spacer()
                Button(L10n.text("Done")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("account-recovery-close")
            }
        }
        .desktopUIFont(.body)
        .padding(20)
        .frame(minWidth: 350, idealWidth: 480, maxWidth: 640, minHeight: 320, idealHeight: 500, maxHeight: 680)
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
            Text(verbatim: account.managementLabel).desktopUIFont(.body, weight: .medium)
            Text(verbatim: account.connectionSummary).desktopUIFont(.callout)
            if account.paused {
                Text(L10n.text("Resume this account in account details before signing in again."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            } else if account.connections.isEmpty {
                Text(L10n.text("This account has no connections.")).foregroundStyle(.secondary)
            } else {
                Text(L10n.text("Sign in to each connection separately. Review its previous access before restoring any bindings."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
            }
        }
        ForEach(account.connections) { row in
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: row.reviewLabel).desktopUIFont(.body, weight: .medium)
                Text(row.pendingRecovery ? row.status.managementLabel + " · " + L10n.text("Review required")
                     : row.status.managementLabel).desktopUIFont(.callout)
                if !row.scopes.isEmpty {
                    let scopes = row.scopeSummary(row.scopes)
                    Text(row.status == .active ? L10n.text("Granted scopes · \(scopes)") : L10n.text("Previous scopes · \(scopes)"))
                        .desktopUIFont(.caption).foregroundStyle(.secondary)
                }
                switch value.availability(for: row) {
                case .accountPaused:
                    if row.paused { Text(L10n.text("Also paused individually.")).desktopUIFont(.callout) }
                case .connectionPaused:
                    Text(L10n.text("Resume this connection in account details before signing in again."))
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                case .missingComponent:
                    Text(L10n.text("The original component is unavailable. Check its installation and reload."))
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                case .unverified:
                    Text(L10n.text("This connection cannot verify the original identity. Manage it separately in account details."))
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                case .signIn, .review:
                    AccountRecoveryControls(workspace: workspace, client: client, workspaceID: target.workspace,
                                            revision: value.revision, account: account, connection: row,
                                            completion: reload, impactInProgress: $checking,
                                            flowPresented: { presenting = $0 })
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
