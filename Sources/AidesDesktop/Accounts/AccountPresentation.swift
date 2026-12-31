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
    /// Determine ambiguity against the full directory, not the filtered rows.
    func displayName(in accounts: [Self]) -> String {
        let duplicate = accounts.contains { $0.id != id && $0.provider == provider && $0.name == name }
        return duplicate ? name + " #" + id.accountTag : name
    }

    func managementLabel(in accounts: [Self]) -> String {
        let title = displayName(in: accounts)
        return provider.isEmpty || provider == name ? title : title + " (" + provider + ")"
    }

    var connectionSummary: String {
        var parts = [L10n.plural("account.connectionCount", count: connections.count)]
        if paused { parts.append(L10n.text("Account paused")) }
        let visible = connections.filter { !paused || $0.status != .paused }
        let groups = Dictionary(grouping:visible, by:\.accessLabel)
        var seen = Set<String>()
        for row in visible where seen.insert(row.accessLabel).inserted {
            let count = groups[row.accessLabel]?.count ?? 0
            let total = count.formatted(.number.locale(L10n.locale))
            parts.append(count == connections.count ? row.accessLabel :
                L10n.text("\(row.accessLabel) (\(total))", id: "account.connectionGroup"))
        }
        return parts.joined(separator: "\n")
    }
}

extension AccountConnectionSummary {
    var accessLabel: String {
        if pendingRecovery && status == .active { return L10n.text("Review required") }
        return status.label(issue: credentialIssue)
    }

    func displayName(in connections: [Self]) -> String {
        let duplicate = connections.contains { $0.id != id && $0.name == name && $0.component == component }
        return duplicate ? name + " #" + id.accountTag : name
    }

    func reviewLabel(in connections: [Self]) -> String {
        let title = displayName(in: connections)
        return component.isEmpty || component == name ? title : title + " (" + component + ")"
    }

    func purpose(in items: [ComponentJSON]) -> String? {
        if let purpose = GoogleDrivePurpose(rawValue: entry) { return purpose.title }
        guard let item = items.first(where: { $0.fieldID == installation.uuidString }),
              let source = item["manifest"]?.items("connectors").first(where: { $0.fieldID == entry })
        else { return nil }
        let title = item.sourceTitle(source)
        return [name, component, ""].contains(title) ? nil : title
    }
}

struct AccountConnectTarget: Identifiable {
    let item: ComponentJSON
    let entry: ComponentJSON
    let revision: Int
    var id: String { item.fieldID + ":" + entry.fieldID }

    private let source: String

    init(item: ComponentJSON, entry: ComponentJSON, revision: Int) {
        self.item = item
        self.entry = entry
        self.revision = revision
        // packageLabel also includes the installation ID and technical metadata.
        // Resolve localized titles once per menu, not once per pair of choices.
        let name = item.componentName
        let title = item.sourceTitle(entry)
        let service = title == name || title.isEmpty ? name : name + " (" + title + ")"
        source = item.isOfficial ? service : service + " [" + item.packageOrigin + "]"
    }

    func menuTitle(in targets: [Self]) -> String {
        let matches = targets.filter { $0.source == source }
        guard matches.count > 1 else { return source }
        let sameInstallation = matches.contains { $0.item.fieldID == item.fieldID && $0.entry.fieldID != entry.fieldID }
        let sameEntry = matches.contains { $0.entry.fieldID == entry.fieldID && $0.item.fieldID != item.fieldID }
        let entryLabel = sameInstallation ? " (" + entry.fieldID + ")" : ""
        let installation = !sameInstallation || sameEntry ? " #" + String(item.fieldID.prefix(8)) : ""
        return source + entryLabel + installation
    }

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
        let canAdd = !AccountConnectTarget.targets(items, revision: snapshot.directory.revision).isEmpty
        Section {
            if workspace.deviceID == nil || workspace.deviceID != workspace.files.board.host {
                Text(verbatim: workspace.accountDevices).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if !snapshot.directory.accounts.isEmpty || filter != .all {
                DesktopPicker(L10n.text("Purpose"), selection: $filter, options: AccountsSnapshot.Filter.options)
                    .accessibilityIdentifier("account-purpose-filter")
            }
            if !canAdd {
                Text(L10n.text("Install a component with an account connection to add an account."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
        if groups.isEmpty {
            Section {
                if filter != .all {
                    Text(L10n.text("No accounts match this purpose.")).foregroundStyle(DesktopSecondary())
                    Button(L10n.text("Show all accounts")) { filter = .all }
                } else if canAdd {
                    Text(L10n.text("No third-party accounts in this workspace.")).foregroundStyle(DesktopSecondary())
                }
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
                                Text(verbatim: account.displayName(in: snapshot.directory.accounts)).desktopUIFont(.body, weight: .medium)
                                if filter == .all, let category = account.category {
                                    Text(category.localizedTitle).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                                }
                                Text(verbatim: account.connectionSummary).desktopUIFont(.callout)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Image(systemName: "chevron.forward").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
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
                        let profile = AppleSourceCopy.title(source.profile)
                        if profile != source.label { Text(verbatim: profile).desktopUIFont(.callout) }
                        if source.device == workspace.deviceID {
                            Text(verbatim: workspace.deviceLabel(source.device)).desktopUIFont(.callout)
                        }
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
