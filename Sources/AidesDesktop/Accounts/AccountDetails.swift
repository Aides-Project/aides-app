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
        return GroupSourceConsent.summary(values, entry:entry, declaration:declaration, method:method) ??
            ComponentStorageProfile.scopeSummary(values, entry:entry, declaration:declaration, method:method)
    }
}

struct AccountDetails: View {
    let workspace: Workspace
    let client: ComponentClient
    let directory: WorkspaceAccountDirectory
    let account: WorkspaceAccountSummary
    let highlighted: UUID?
    let navigate: (AccountLocation?) -> Void
    let presentEditor: (AccountEditorSession) -> Void
    let pause: (AccountActionScope, Bool, String) -> Void
    let recover: (AccountRecoveryTarget) -> Void
    let retire: (AccountRetirementRequest) -> Void
    let reload: () -> Void
    let editingMetadata: (Bool) -> Void

    var body: some View {
        if let highlighted, let row = account.connections.first(where: { $0.id == highlighted }) {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: account.name).desktopUIFont(.body, weight: .semibold)
                    Text(verbatim: [account.provider, account.category?.localizedTitle ?? L10n.text("Uncategorized")]
                        .joined(separator: " · ")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                connectionDetail(row)
            } header: { installationHeading(row) }
        } else {
            accountOverview
        }
    }

    @ViewBuilder private var accountOverview: some View {
        Section {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: account.name).desktopUIFont(.body, weight: .semibold)
                Text(verbatim: [account.provider, account.category?.localizedTitle ?? L10n.text("Uncategorized")]
                    .joined(separator: " · ")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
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
            DisclosureGroup(L10n.text("Technical details")) {
                Text(verbatim: account.id.uuidString).desktopUIFont(.caption).textSelection(.enabled)
            }
            Button(L10n.text("Permanently remove account…"), role: .destructive) {
                request(.all, remove: true)
            }
            .accessibilityIdentifier("account-remove")
        }
    }

    private var installations: [UUID] {
        var seen = Set<UUID>()
        return account.connections.map(\.installation).filter { seen.insert($0).inserted }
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

    private func installationHeading(_ row: AccountConnectionSummary) -> some View {
        let item = client.installations.first { UUID(uuidString: $0.fieldID) == row.installation }
        let name = item?.componentCopy.message("component.name") ?? row.component
        let duplicate = account.connections.contains { $0.component == row.component && $0.installation != row.installation }
        return Label {
            DesktopSectionHeader(duplicate ? name + " · " + row.installation.accountTag : name)
        } icon: {
            InstalledComponentIcon(item: item, size: 16)
        }
    }

    @ViewBuilder private func installationSection(_ id: UUID) -> some View {
        let rows = account.connections(in: id)
        Section {
            ForEach(rows) { connection in
                let duplicate = rows.contains { $0.id != connection.id && $0.name == connection.name }
                Button {
                    navigate(.init(workspace: directory.workspaceID, destination: .connection(connection.id)))
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: connection.status == .active && !connection.pendingRecovery ? "link" : "exclamationmark.circle")
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: connection.name + (duplicate ? " · " + connection.id.accountTag : ""))
                            Text(verbatim: [connectionPurpose(connection), connection.accessLabel].joined(separator: " · "))
                                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                    }
                    .padding(.vertical, 5)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .focusable(true, interactions: .activate)
                .accessibilityIdentifier("account-open-connection-" + connection.id.uuidString)
                .id(AccountDestination.connection(connection.id))
            }
            if rows.contains(where: { $0.status != .disconnected }) {
                Button(L10n.text("Disconnect only this component…"), role: .destructive) {
                    request(.installation(id))
                }
                .accessibilityIdentifier("account-disconnect-installation-" + id.uuidString)
            }
        } header: {
            if let first = rows.first { installationHeading(first) }
        }
    }

    private func connectionPurpose(_ row: AccountConnectionSummary) -> String {
        if let purpose = GoogleDrivePurpose(rawValue: row.entry) { return purpose.title }
        guard let item = client.installations.first(where: { $0.fieldID == row.installation.uuidString }),
              let entry = item["manifest"]?.items("connectors").first(where: { $0.fieldID == row.entry })
        else { return row.entry }
        return item.sourceTitle(entry)
    }

    private func connectionDetail(_ connection: AccountConnectionSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(verbatim: connection.name).desktopUIFont(.body, weight: .medium)
            } icon: {
                Image(systemName: connection.id == highlighted ? "arrow.right.circle" : "link")
            }
            Text(verbatim: [connectionPurpose(connection), connection.accessLabel].filter { !$0.isEmpty }.joined(separator: " · "))
                .desktopUIFont(.callout)
            if account.paused && connection.status == .paused {
                Text(connection.paused ? L10n.text("Also paused individually.") : L10n.text("Paused by the account."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if connection.custodyUnavailable == true {
                Text(L10n.text("The server cannot verify this connection. Reopen the original workspace on its server. Removing a device does not transfer credentials."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            } else {
                Text(L10n.text("Managed by the workspace server")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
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
                Text(L10n.text("No Area bindings.")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            } else {
                ForEach(connection.bindings) { binding in bindingSummary(binding, connection:connection) }
            }
            if connection.custodyUnavailable != true {
                AccountRecoveryControls(workspace: workspace, client: client, workspaceID: directory.workspaceID,
                                        revision: directory.revision,
                                        account: account, connection: connection, completion: reload, presentEditor: presentEditor)
            }
            DisclosureGroup(L10n.text("Technical details")) {
                SettingsDetail(L10n.text("Installation ID"), value: connection.installation.uuidString)
                SettingsDetail(L10n.text("Connection ID"), value: connection.id.uuidString)
                SettingsDetail(L10n.text("Connector"), value: connection.entry)
                SettingsDetail(L10n.text("Connection method"), value: connection.declaration + " · " + connection.method)
                ForEach(connection.bindings) { binding in
                    SettingsDetail(binding.areaName + " · " + binding.name, value: binding.id.uuidString)
                }
            }
            SettingsActions { connectionActions(connection) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("account-connection-" + connection.id.uuidString)
    }

    private func bindingSummary(_ binding: AccountBindingSummary, connection: AccountConnectionSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            let duplicate = connection.bindings.contains {
                $0.id != binding.id && $0.name == binding.name && $0.areaName == binding.areaName
            }
            Label([binding.areaName, binding.name, duplicate ? binding.id.accountTag : "",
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
        .foregroundStyle(DesktopSecondary())
    }

    @ViewBuilder private func connectionActions(_ row: AccountConnectionSummary) -> some View {
        if row.status != .disconnected {
            Button(row.paused ? L10n.text("Resume connection") : L10n.text("Pause connection")) {
                pause(scope([row.id]), !row.paused, row.reviewLabel)
            }.disabled(account.paused || row.custodyUnavailable == true)
            .accessibilityIdentifier("account-pause-connection-" + row.id.uuidString)
            Button(L10n.text("Disconnect…"), role: .destructive) { request(.connection(row.id)) }
                .accessibilityIdentifier("account-disconnect-connection-" + row.id.uuidString)
        }
        Button(L10n.text("Remove connection…"), role: .destructive) { request(.connection(row.id), remove: true) }
            .accessibilityIdentifier("account-remove-connection-" + row.id.uuidString)
    }

    private func scope(_ ids: [UUID]?) -> AccountActionScope {
        .init(workspace: directory.workspaceID, revision: directory.revision, account: account.id, connections: ids)
    }

    private func request(_ target: AccountRetirementRequest.Target, remove: Bool = false) {
        retire(.init(directory: directory, account: account, target: target, remove: remove))
    }
}
