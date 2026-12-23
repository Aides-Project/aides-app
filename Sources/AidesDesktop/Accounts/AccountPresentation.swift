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

extension AccountConnectionStatus {
    var managementLabel: String {
        switch self {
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
        for status in [AccountConnectionStatus.active, .paused, .reauthorizationRequired, .disconnected] {
            let count = connections.filter { $0.status == status }.count
            guard count > 0, !(paused && status == .paused) else { continue }
            parts.append(count == connections.count ? status.managementLabel : "\(status.managementLabel) (\(count))")
        }
        return parts.joined(separator: " · ")
    }
}

extension AccountConnectionSummary {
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
    let connect: (AccountConnectTarget) -> Void

    var body: some View {
        let groups = snapshot.groups(filter)
        Section {
            Text(verbatim: workspace.accountDevices).desktopUIFont(.callout).foregroundStyle(.secondary)
            Picker(L10n.text("Purpose"), selection: $filter) {
                Text(L10n.text("All purposes")).tag(AccountsSnapshot.Filter.all)
                ForEach(AccountCategory.allCases, id: \.self) { value in
                    Text(value.localizedTitle).tag(AccountsSnapshot.Filter.category(value))
                }
                Text(L10n.text("Uncategorized")).tag(AccountsSnapshot.Filter.uncategorized)
            }.desktopSelectionControl().accessibilityIdentifier("account-purpose-filter")
            addAccount
        }
        if groups.isEmpty {
            Section {
                Text(snapshot.directory.accounts.isEmpty ? L10n.text("No accounts in this workspace.")
                     : L10n.text("No accounts match this purpose."))
                    .foregroundStyle(.secondary)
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
                                Text(verbatim: account.name).desktopUIFont(.body, weight: .medium)
                                Text(verbatim: [account.id.accountTag, account.category?.localizedTitle ?? L10n.text("Uncategorized")]
                                    .joined(separator: " · ")).desktopUIFont(.callout).foregroundStyle(.secondary)
                                Text(verbatim: account.connectionSummary).desktopUIFont(.callout)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .focusable(true, interactions: .activate)
                    .accessibilityIdentifier("settings-account-" + account.id.uuidString)
                }
            } header: {
                DesktopSectionHeader(group.id.isEmpty ? L10n.text("Other") : group.id)
            }
        }
        if !snapshot.systemSources.isEmpty && filter == .all {
            Section {
                ForEach(snapshot.systemSources) { source in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: source.label).desktopUIFont(.body, weight: .medium)
                        Text(verbatim: [source.profile, workspace.deviceLabel(source.device), source.actions.joined(separator: ", ")]
                            .joined(separator: " · ")).desktopUIFont(.callout)
                        if source.device == workspace.deviceID, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy") {
                            Link(L10n.text("Open Privacy & Security"), destination: url).desktopLink()
                        } else {
                            Text(L10n.text("Change system access on \(workspace.deviceLabel(source.device))."))
                                .desktopUIFont(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { DesktopSectionHeader(L10n.text("Managed by macOS")) }
        }
    }

    @ViewBuilder private var addAccount: some View {
        let choices = AccountConnectTarget.targets(items, revision: snapshot.directory.revision)
        if choices.isEmpty {
            Text(L10n.text("Install a component with an account connection to add an account."))
                .desktopUIFont(.callout).foregroundStyle(.secondary)
        } else {
            Menu {
                ForEach(choices) { choice in
                    Button { connect(choice) } label: {
                        let suffix = String(choice.item.fieldID.prefix(8))
                        Label([choice.item.packageLabel, suffix, choice.item.displayName("connector", choice.entry)]
                            .joined(separator: " · "), systemImage: choice.item.componentSymbol)
                    }
                }
            } label: {
                Label(L10n.text("Add account…"), systemImage: "plus")
            }
            .accessibilityIdentifier("settings-account-add")
        }
    }
}
