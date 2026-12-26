import AidesCore
import SwiftUI

extension AccountConnectionSummary {
    func bindingLabel(_ binding: AccountBindingSummary) -> String {
        guard binding.enabled else { return L10n.text("Disabled") }
        return status == .active ? L10n.text("Enabled") : L10n.text("Blocked by connection status")
    }

    func scopeSummary(_ values: [String]) -> String {
        if entry == "repository", declaration == "account", method == "oauth" {
            return values.map(GitHubPermissions.title).joined(separator:", ")
        }
        return ComponentStorageProfile.scopeSummary(values, entry:entry, declaration:declaration, method:method)
    }
}

struct AccountDetails: View {
    let workspace: Workspace
    let client: ComponentClient
    let directory: WorkspaceAccountDirectory
    let account: WorkspaceAccountSummary
    let highlighted: UUID?
    let pause: (AccountActionScope, Bool, String) -> Void
    let recover: (AccountRecoveryTarget) -> Void
    let retire: (AccountRetirementRequest) -> Void
    let reload: () -> Void
    let editingMetadata: (Bool) -> Void

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: account.name).desktopUIFont(.body, weight: .semibold)
                Text(verbatim: [account.provider, account.id.accountTag, account.category?.localizedTitle ?? L10n.text("Uncategorized")]
                    .joined(separator: " · ")).desktopUIFont(.callout).foregroundStyle(.secondary)
                Text(verbatim: account.connectionSummary).desktopUIFont(.callout)
            }
            AccountMetadataControls(workspace: workspace, client: client, revision: directory.revision,
                                    account: account, completion: reload, editingChanged: editingMetadata)
            SettingsActions { accountActions }
        }
        ForEach(installations, id: \.self) { installation in
            installationSection(installation)
        }
        Section {
            Button(L10n.text("Permanently remove account…"), role: .destructive) {
                request(.all, remove: true)
            }
            .accessibilityIdentifier("account-remove")
        }
    }

    private var installations: [UUID] {
        var seen = Set<UUID>()
        let ids = account.connections.map(\.installation).filter { seen.insert($0).inserted }
        guard let id = account.connections.first(where: { $0.id == highlighted })?.installation else { return ids }
        return [id] + ids.filter { $0 != id }
    }

    @ViewBuilder private var accountActions: some View {
        Button(account.paused ? L10n.text("Resume account") : L10n.text("Pause account")) {
            pause(scope(nil), !account.paused, account.managementLabel)
        }.accessibilityIdentifier("account-pause")
        if !account.connections.isEmpty {
            Button(L10n.text("Reauthorize this account…")) {
                recover(.init(workspace: directory.workspaceID, account: account.id))
            }
            .focusable(true, interactions: .activate)
            .accessibilityIdentifier("account-reauthorize")
        }
        if account.connections.contains(where: { $0.status != .disconnected }) {
            Button(L10n.text("Disconnect all…"), role: .destructive) { request(.all) }
                .accessibilityIdentifier("account-disconnect-all")
        }
    }

    @ViewBuilder private func installationSection(_ id: UUID) -> some View {
        let item = client.installations.first { UUID(uuidString: $0.fieldID) == id }
        let rows = account.connections(in: id, highlighting: highlighted)
        let name = item?.componentCopy.message("component.name") ?? rows.first?.component ?? L10n.text("Unknown")
        Section {
            ForEach(rows) { connection in
                connectionDetail(connection)
            }
            if rows.contains(where: { $0.status != .disconnected }) {
                Button(L10n.text("Disconnect only this component…"), role: .destructive) {
                    request(.installation(id))
                }
                .accessibilityIdentifier("account-disconnect-installation-" + id.uuidString)
            }
        } header: {
            Label {
                DesktopSectionHeader(name + " · " + id.accountTag)
            } icon: {
                InstalledComponentIcon(item: item, size: 16)
            }
        }
    }

    private func connectionDetail(_ connection: AccountConnectionSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(verbatim: connection.name + " · " + connection.id.accountTag).desktopUIFont(.body, weight: .medium)
            } icon: {
                Image(systemName: connection.id == highlighted ? "arrow.right.circle" : "link")
            }
            let purpose = GoogleDrivePurpose(rawValue:connection.entry)
            Text(verbatim: [purpose?.title ?? connection.entry, connection.declaration == connection.entry ? "" : connection.declaration,
                            connection.accessLabel].filter { !$0.isEmpty }.joined(separator: " · "))
                .desktopUIFont(.callout)
            if account.paused && connection.status == .paused {
                Text(connection.paused ? L10n.text("Also paused individually.") : L10n.text("Paused by the account."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
            }
            if connection.custodyUnavailable == true {
                Text(L10n.text("The server cannot verify this connection. Reopen the original workspace on its server. Removing a device does not transfer credentials."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
            } else {
                Text(L10n.text("Managed by the workspace server")).desktopUIFont(.callout).foregroundStyle(.secondary)
            }
            if !connection.scopes.isEmpty {
                let scopes = connection.scopeSummary(connection.scopes)
                Text(connection.status == .active ? L10n.text("Granted scopes · \(scopes)") : L10n.text("Previous scopes · \(scopes)"))
                    .desktopUIFont(.callout).textSelection(.enabled)
                    .help(connection.scopes.joined(separator: ", "))
            }
            if connection.entry == "repository", connection.method == "oauth", connection.declaration == "account" {
                GitHubAuthorizationManagement()
            }
            if MicrosoftGrant(connection) != nil { MicrosoftAccountNotice() }
            if connection.bindings.isEmpty {
                Text(L10n.text("No Area bindings.")).desktopUIFont(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(connection.bindings) { binding in bindingSummary(binding, connection:connection) }
            }
            AccountRecoveryControls(workspace: workspace, client: client, workspaceID: directory.workspaceID,
                                    revision: directory.revision,
                                    account: account, connection: connection, completion: reload)
            SettingsActions { connectionActions(connection) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("account-connection-" + connection.id.uuidString)
    }

    private func bindingSummary(_ binding: AccountBindingSummary, connection: AccountConnectionSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label([binding.areaName, binding.name, binding.id.accountTag,
                   connection.bindingLabel(binding)]
                .filter { !$0.isEmpty }.joined(separator: " · "), systemImage: "folder")
            if !binding.operations.isEmpty {
                Text(L10n.text("Operations · \(binding.operations.joined(separator: ", "))"))
            }
            if !binding.rules.isEmpty {
                let names = binding.rules.enumerated().map { index, id in
                    binding.ruleNames.indices.contains(index) && !binding.ruleNames[index].isEmpty
                        ? binding.ruleNames[index] : id.accountTag
                }
                Text(L10n.text("Automations (\(binding.rules.count)) · \(names.joined(separator: ", "))"))
            }
        }
        .desktopUIFont(.callout)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private func connectionActions(_ row: AccountConnectionSummary) -> some View {
        if row.status != .disconnected {
            Button(row.paused ? L10n.text("Resume connection") : L10n.text("Pause connection")) {
                pause(scope([row.id]), !row.paused, row.reviewLabel)
            }.disabled(account.paused)
            Button(L10n.text("Disconnect…"), role: .destructive) { request(.connection(row.id)) }
        }
        Button(L10n.text("Remove connection…"), role: .destructive) { request(.connection(row.id), remove: true) }
    }

    private func scope(_ ids: [UUID]?) -> AccountActionScope {
        .init(workspace: directory.workspaceID, revision: directory.revision, account: account.id, connections: ids)
    }

    private func request(_ target: AccountRetirementRequest.Target, remove: Bool = false) {
        retire(.init(directory: directory, account: account, target: target, remove: remove))
    }
}
