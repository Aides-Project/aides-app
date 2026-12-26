import AidesCore
import SwiftUI

extension UUID {
    var accountTag: String { String(uuidString.prefix(8)) }
}

extension AccountCategory {
    var localizedTitle: String {
        switch self {
        case .personal: L10n.text("Personal")
        case .education: L10n.text("Education")
        case .work: L10n.text("Work")
        case .other: L10n.text("Other")
        }
    }
}

extension AccountsSnapshot.Filter {
    static var options: [DesktopOption<Self>] {
        var rows: [DesktopOption<Self>] = [.init(.all, L10n.text("All purposes"))]
        for category in AccountCategory.allCases {
            rows.append(.init(.category(category), category.localizedTitle))
        }
        rows.append(.init(.uncategorized, L10n.text("Uncategorized")))
        return rows
    }
}

extension AccountConnectionStatus {
    var managementLabel: String { label(issue: nil) }

    func label(issue: AccountCredentialIssue?) -> String {
        if self == .reauthorizationRequired, let issue {
            switch issue {
            case .expired: return L10n.text("Credential expired")
            case .notConfigured: return L10n.text("Sign-in not configured")
            case .credentialUnavailable: return L10n.text("Credential unavailable")
            }
        }
        return switch self {
        case .active: L10n.text("Connected")
        case .paused: L10n.text("Paused")
        case .reauthorizationRequired: L10n.text("Reauthorization required")
        case .disconnected: L10n.text("Disconnected")
        }
    }
}

extension WorkspaceAccountSummary {
    var managementLabel: String { [name, provider, id.accountTag].joined(separator: " · ") }

    var connectionSummary: String {
        var parts = [connections.count == 1 ? L10n.text("1 connection") : L10n.text("\(connections.count) connections")]
        if paused { parts.append(L10n.text("Account paused")) }
        let visible = connections.filter { !paused || $0.status != .paused }
        let groups = Dictionary(grouping:visible, by:\.accessLabel)
        var seen = Set<String>()
        for row in visible where seen.insert(row.accessLabel).inserted {
            let count = groups[row.accessLabel]?.count ?? 0
            parts.append(count == connections.count ? row.accessLabel : "\(row.accessLabel) (\(count))")
        }
        return parts.joined(separator: " · ")
    }
}

extension AccountConnectionSummary {
    var accessLabel: String {
        if pendingRecovery && status == .active { return L10n.text("Review required") }
        return status.label(issue: credentialIssue)
    }

    var reviewLabel: String {
        [component, installation.accountTag, entry, name, id.accountTag].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct AccountConnectTarget: Identifiable {
    let item: ComponentJSON
    let entry: ComponentJSON
    let revision: Int
    var id: String { item.fieldID + ":" + entry.fieldID }

    static func targets(_ items: [ComponentJSON], revision: Int) -> [Self] {
        items.filter(\.canJoinArea).flatMap { item in
            ComponentSettingsEntry.list(in: item).compactMap { row in
                guard row.kind == "connector",
                      item["connectors"]?[row.definition.fieldID]?.items("connections").isEmpty == false else { return nil }
                return Self(item: item, entry: row.definition, revision: revision)
            }
        }
    }
}

struct AccountsIndex: View {
    let workspace: Workspace
    let snapshot: AccountsSnapshot
    let items: [ComponentJSON]
    @Binding var filter: AccountsSnapshot.Filter
    let select: (AccountLocation) -> Void

    var body: some View {
        let groups = snapshot.groups(filter)
        Section {
            Text(verbatim: workspace.accountDevices).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            DesktopPicker(L10n.text("Purpose"), selection: $filter, options: AccountsSnapshot.Filter.options)
                .accessibilityIdentifier("account-purpose-filter")
            if AccountConnectTarget.targets(items, revision: snapshot.directory.revision).isEmpty {
                Text(L10n.text("Install a component with an account connection to add an account."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
        if groups.isEmpty {
            Section {
                Text(snapshot.directory.accounts.isEmpty ? L10n.text("No third-party accounts in this workspace.")
                     : L10n.text("No accounts match this purpose."))
                    .foregroundStyle(DesktopSecondary())
            }
        }
        ForEach(groups) { group in
            Section {
                ForEach(group.accounts) { account in
                    Button {
                        select(.init(workspace: snapshot.directory.workspaceID, destination: .account(account.id)))
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: account.name).desktopUIFont(.body, weight: .regular)
                                let duplicate = group.accounts.contains { $0.id != account.id && $0.name == account.name }
                                let category = account.category?.localizedTitle ?? L10n.text("Uncategorized")
                                Text(verbatim: duplicate ? category + " · " + account.id.accountTag : category)
                                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                                Text(verbatim: account.connectionSummary).desktopUIFont(.callout)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .focusable(true, interactions: .activate)
                    .accessibilityIdentifier("settings-account-" + account.id.uuidString)
                    .id(AccountDestination.account(account.id))
                }
            } header: {
                DesktopSectionHeader(group.id.isEmpty ? L10n.text("Other") : group.id)
            }
        }
        if !snapshot.systemSources.isEmpty && filter == .all {
            Section {
                ForEach(snapshot.systemSources) { source in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: source.label).desktopUIFont(.body, weight: .regular)
                        Text(verbatim: [AppleSourceCopy.title(source.profile), workspace.deviceLabel(source.device)]
                            .joined(separator: " · ")).desktopUIFont(.callout)
                        Text(verbatim: source.actions.map(AppleSourceCopy.operation).joined(separator: ", "))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        if source.device == workspace.deviceID, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy") {
                            Link(L10n.text("Open Privacy & Security"), destination: url).desktopLink()
                        } else {
                            Text(L10n.text("Change system access on \(workspace.deviceLabel(source.device))."))
                                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        }
                    }
                }
            } header: { DesktopSectionHeader(L10n.text("Managed by macOS")) }
        }
    }
}
