import AidesCore
import SwiftUI

extension ComponentClient {
    private func access(_ id: String) -> ComponentJSON? {
        catalog?["accountAccess"]?[id]
    }

    func accountLabel(_ account: ComponentJSON) -> String {
        access(account.fieldID)?["label"]?.stringValue ?? account.fieldName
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
                                  credentialIssue:credentialIssue(key))
    }
}

extension AccountAccessIssue {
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
            Text(verbatim:issue.label).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal:false,vertical:true)
            if let navigation, workspace.currentWorkspaceID == issue.workspace {
                Button(L10n.text("Manage connection…")) {
                    guard workspace.currentWorkspaceID == issue.workspace, workspace.isConnected,
                          !workspace.hasPendingTransition else { return }
                    if inSheet { dismiss() }
                    navigation.open(issue.workspace,issue.connection)
                }
                .disabled(!workspace.isConnected || workspace.hasPendingTransition)
                .accessibilityIdentifier("manage-unavailable-connection")
            }
        }
        .accessibilityElement(children:.contain)
    }
}
