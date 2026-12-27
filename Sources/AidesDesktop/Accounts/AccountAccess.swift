import AidesCore
import SwiftUI

extension ComponentClient {
    private func access(_ id: String) -> ComponentJSON? {
        catalog?["accountAccess"]?[id]
    }

    func accountLabel(_ account: ComponentJSON) -> String {
        guard let row = access(account.fieldID), let label = row["label"]?.stringValue else { return account.fieldName }
        guard let id = UUID(uuidString: account.fieldID) else { return label }
        return accountNames(row, id: id, known: account.fieldName)?.label(for: id) ?? label
    }

    private func accountNames(_ row: ComponentJSON, id: UUID, known: String?) -> AccountAccessIssue.Names? {
        if let name = row["connectionName"]?.stringValue {
            return .init(connection: name, alias: row["alias"]?.stringValue, duplicate: row.flag("duplicate"))
        }
        guard let known, !known.isEmpty, let text = row["label"]?.stringValue else { return nil }
        return .legacy(text, id: id, known: known, peers: catalog?["accountAccess"]?.objectValue ?? [:])
    }

    /// Only a legacy host may omit the entire table. A malformed or
    /// individually missing row must not enable a connection in the picker.
    func accountStatus(_ id: String) -> AccountConnectionStatus {
        guard catalog?["accountAccess"] != nil else { return .active }
        guard let item = access(id), let status = AccountConnectionStatus(rawValue:item.text("status"))
        else { return .disconnected }
        if status == .active, let expiration = item["expiresAt"]?.intValue,
           Double(expiration) <= Date.now.timeIntervalSince1970 { return .reauthorizationRequired }
        return status
    }

    func credentialIssue(_ id: String) -> AccountCredentialIssue? {
        guard accountStatus(id) == .reauthorizationRequired, let row = access(id) else { return nil }
        if let expiry = row["expiresAt"]?.intValue, Double(expiry) <= Date.now.timeIntervalSince1970 {
            return .expired
        }
        return AccountCredentialIssue(rawValue:row.text("credentialIssue"))
    }

    var availableAccounts: [ComponentJSON] {
        connections.filter { accountStatus($0.fieldID) == .active }
    }

    func accountExpiry(for binding: ComponentJSON) -> Int? {
        guard binding.flag("enabled"), let id = binding["connection"]?.stringValue,
              let row = access(id), row["status"] == .string("active") else { return nil }
        return row["expiresAt"]?.intValue
    }

    /// A disabled page can contain a stale connector version. Only the host
    /// can identify the retained relationship after a revocation or regrant.
    func accountIssue(for binding: ComponentJSON) -> AccountAccessIssue? {
        guard catalog?["accountAccess"] != nil,
              binding.text("kind") == "connector" || catalog?.strings("unavailablePages").contains(binding.fieldID) == true,
              let workspace = UUID(uuidString:catalog?.text("workspaceID") ?? ""),
              let id = UUID(uuidString:binding.fieldID), bindings.contains(binding) else { return nil }
        let connector: ComponentJSON
        if binding.text("kind") == "connector" {
            connector = binding
        } else {
            guard let source = bindings.first(where: { $0["id"] == binding["connector"] }),
                  source["area"] == binding["area"], source["installation"] == binding["installation"],
                  source.text("kind") == "connector", source.items("projects").isEmpty else { return nil }
            connector = source
        }
        let key = connector.text("connection")
        guard let connection = UUID(uuidString:key), let row = access(key),
              let label = row["label"]?.stringValue else { return nil }
        let status = accountStatus(key)
        guard status != .active || (!connector.flag("enabled") && row.flag("pendingRecovery")) else { return nil }
        return AccountAccessIssue(id:id,workspace:workspace,connection:connection,label:label,status:status,
                                  credentialIssue:credentialIssue(key),
                                  names:accountNames(row, id: connection, known: connections.first { $0.fieldID == key }?.fieldName))
    }
}

extension AccountAccessIssue.Names {
    /// Old catalogs supplied only a combined title. Match complete known suffixes
    /// from this same catalog. Neither aliases nor names can be split on punctuation.
    static func legacy(_ text: String, id: UUID, known: String, peers: [String:ComponentJSON]) -> Self? {
        let code = " · " + id.accountTag
        let base = text != known && text.hasSuffix(code) ? String(text.dropLast(code.count)) : text
        let suffix = " · " + known
        guard base == known || base.hasSuffix(suffix) else { return nil }
        let duplicate = peers.contains { key, row in
            guard let other = UUID(uuidString: key), other != id, let title = row["label"]?.stringValue else { return false }
            return title == base || title == base + " · " + other.accountTag
        }
        return .init(connection: known, alias: base == known ? nil : String(base.dropLast(suffix.count)), duplicate: duplicate)
    }
}

extension AccountAccessIssue {
    var displayLabel: String {
        if let names {
            var lines = [String]()
            for part in [names.source, names.alias, names.connection].compactMap({ $0 }) where !lines.contains(part) {
                lines.append(part)
            }
            if names.duplicate { lines.append("#" + connection.accountTag) }
            return lines.joined(separator: "\n")
        }
        // Older chat replies and disconnected rows have no separate name.
        // Keep the supplied text intact when it cannot be verified.
        let suffix = " · " + connection.accountTag
        return label.hasSuffix(suffix) ? String(label.dropLast(suffix.count)) + "\n#" + connection.accountTag : label
    }

    var reason: String {
        status == .active ? L10n.text("Review required") : status.label(issue:credentialIssue)
    }
}

struct AccountAccessNotice: View {
    let workspace: Workspace
    let issue: AccountAccessIssue
    var inSheet = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accountNavigation) private var navigation

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Label(issue.reason,systemImage:issue.status == .paused ? "pause.circle" : "exclamationmark.triangle")
                .desktopUIFont(.callout,weight:.medium)
            Text(verbatim:issue.displayLabel).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal:false,vertical:true)
            if let navigation, workspace.currentWorkspaceID == issue.workspace {
                Button(L10n.text("Manage connection…")) {
                    guard workspace.currentWorkspaceID == issue.workspace, workspace.isConnected,
                          !workspace.hasPendingTransition else { return }
                    if inSheet { dismiss() }
                    navigation.open(issue.workspace,issue.connection)
                }
                .buttonStyle(.desktopFlat)
                .disabled(!workspace.isConnected || workspace.hasPendingTransition)
                .accessibilityIdentifier("manage-unavailable-connection")
            }
        }
        .accessibilityElement(children:.contain)
    }
}
