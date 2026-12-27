import AidesCore
import SwiftUI

struct ComponentManagedAccounts: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    @Binding var confirmation: ComponentConfirmation?
    @Binding var receipt: MailDisconnectReceipt?
    @Binding var error: String?
    var installationID: String?

    enum Access: Equatable {
        case loading, legacy, workspace(UUID), unavailable

        static func resolve(_ response: ComponentJSON, revision: Int, workspace: UUID?, catalog: ComponentJSON?) -> Self {
            guard response["revision"]?.intValue == revision else { return .unavailable }
            guard response["workspaceAccounts"] != nil else { return .legacy }
            guard response.flag("workspaceAccounts"), let workspace,
                  catalog?["workspaceID"]?.stringValue.flatMap(UUID.init(uuidString:)) == workspace else {
                return .unavailable
            }
            return .workspace(workspace)
        }
    }

    static func scoped(_ rows: [ComponentJSON], to installation: String?) -> [ComponentJSON] {
        guard let installation else { return rows }
        guard UUID(uuidString: installation) != nil else { return [] }
        return rows.filter { $0.text("installation") == installation }
    }

    @Environment(\.accountNavigation) private var navigation
    @ViewState private var access = Access.loading
    @ViewState private var directoryVersion: Int?

    var body: some View {
        Section {
            if workspace.componentAccountChannel == nil {
                Text(L10n.text("Reconnect in Settings → Server to manage components."))
            } else {
                Text(verbatim: workspace.accountDevices)
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                switch access {
                case .loading:
                    ProgressView().controlSize(.small)
                case .unavailable:
                    Text(L10n.text("Could not check account access. Reload to confirm the workspace and permissions."))
                        .foregroundStyle(DesktopWarning())
                case .legacy, .workspace:
                    if access == .legacy {
                        Text(L10n.text("Update the App Server to test connections and replace credentials from any paired device."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                    if case .workspace(let workspaceID) = access, directoryVersion == 1, installationID == nil {
                        Button(L10n.text("Manage accounts…")) { navigation?.open(workspaceID, nil) }
                            .disabled(navigation == nil)
                    }
                    let rows = Self.scoped(client.connections, to: installationID)
                    if rows.isEmpty {
                        Text(L10n.text("No accounts are connected to this installation."))
                            .foregroundStyle(DesktopSecondary())
                    }
                    ForEach(rows, id: \.fieldID) { account in
                        ManagedAccountRow(workspace: workspace, client: client, account: account, revision: revision,
                                          access: access, directoryVersion: directoryVersion) { requestDisconnect(account) }
                    }
                }
            }
        } header: {
            DesktopSectionHeader(L10n.text("Connected accounts"))
        }
        .task(id: client.activityStamp) {
            access = .loading
            directoryVersion = nil
            guard workspace.componentAccountChannel != nil else { return }
            do {
                let response = try await client.request("revision")
                if response["accountDirectory"] != nil { directoryVersion = response["accountDirectory"]?.intValue ?? -1 }
                access = Access.resolve(response, revision: revision, workspace: workspace.currentWorkspaceID,
                                        catalog: client.catalog)
            } catch {
                if !Task.isCancelled { access = .unavailable }
            }
        }
    }

    private func requestDisconnect(_ account: ComponentJSON) {
        let mode = access
        let summary = [workspace.accountDevices, account.disconnectSummary].joined(separator: "\n")
        confirmation = ComponentConfirmation(title: L10n.text("Disconnect account?"), summary: summary,
            button: L10n.text("Disconnect"), destructive: true) {
            guard workspace.componentAccountChannel != nil, mode == access else { throw CancellationError() }
            let id: UUID?
            switch mode {
            case .workspace(let expected):
                guard expected == workspace.currentWorkspaceID else { throw CancellationError() }
                id = expected
            case .legacy: id = nil
            default: throw CancellationError()
            }
            do {
                let result = try await client.disconnectAccount(account, at: revision, workspace: id)
                receipt = MailDisconnectReceipt(account: account, result: result)
                if receipt == nil, account.text("method") == "oauth", result.text("provider") != "accepted" {
                    error = L10n.text("The workspace disconnected this account. Revocation was not confirmed. Revoke access with the provider.")
                }
            } catch {
                self.error = L10n.text("Disconnect was not confirmed. Reload to check the account before trying again.")
            }
        }
    }
}

extension Workspace {
    var accountDevices: String {
        let initiator = deviceID.map { deviceLabel($0) } ?? L10n.text("This Mac")
        let host = files.board.host.map { deviceLabel($0) } ?? L10n.text("Workspace host")
        return L10n.text("Managing from \(initiator). Credentials stay on \(host).")
    }
}

struct ManagedAccountRow: View {
    let workspace: Workspace
    let client: ComponentClient
    let account: ComponentJSON
    let revision: Int
    let access: ComponentManagedAccounts.Access
    var directoryVersion: Int? = nil
    let disconnect: () -> Void
    @Environment(\.accountNavigation) private var navigation

    @ViewState var expanded = false
    @ViewState private var review: ComponentAccountReview?
    @ViewState private var failed = false
    @ViewState private var testing = false
    @ViewState private var testResult: ComponentAccountReview.Result?
    // Keep the reviewed account fixed while the row reloads. A transient nil
    // review must not unmount a draft or leave an empty sheet behind.
    private struct TokenEdit: Identifiable {
        let id = UUID()
        let review: ComponentAccountReview
    }
    @ViewState private var editing: TokenEdit?

    private var installation: ComponentJSON? {
        client.installations.first { $0["id"] == account["installation"] }
    }

    private struct ReviewTarget: Equatable {
        let access: ComponentManagedAccounts.Access
        let epoch: UUID
        let revision: Int
        let account: ComponentJSON
        let expanded: Bool
    }

    private var target: ReviewTarget {
        ReviewTarget(access: access, epoch: client.epoch, revision: revision, account: account, expanded: expanded)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                if let installation {
                    ComponentLabel(item: installation).desktopUIFont(.callout)
                }
                Text(verbatim: account.accountDetail).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                DisclosureGroup(L10n.text("Technical details")) {
                    Text(verbatim: account.fieldID).desktopUIFont(.caption).textSelection(.enabled)
                    ForEach(account.strings("scopes"), id: \.self) { scope in
                        Text(verbatim: scope).desktopUIFont(.caption).textSelection(.enabled)
                    }
                }
                if let review {
                    Text(review.status.message).desktopUIFont(.callout)
                    if review.allowsReplacement, review.status == .connected {
                        Text(L10n.text("The host will contact this service to test the credential without changing your data."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    }
                    if let testResult {
                        Text(CloudflareConnection.testMessage(testResult,account:account))
                            .desktopUIFont(.callout).accessibilityIdentifier("account-test-result")
                    }
                } else if failed {
                    Text(L10n.text("Could not check account access. Reload to confirm the workspace and permissions."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                } else if access != .legacy {
                    ProgressView().controlSize(.small)
                }
                SettingsActions { controls }
            }
        } label: {
            let status = client.accountStatus(account.fieldID)
            let entry = account.text("entry")
            let source = installation.flatMap { item in
                item.serviceEntries.contains(entry) ? item.sourceTitle(.object(["id": .string(entry)])) : nil
            }
            let peers = client.connections.filter {
                $0["installation"] == account["installation"] && $0["entry"] == account["entry"]
            }
            let name = client.sourceAccountTitle(account, in: peers)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: name).desktopUIFont(.body, weight: .medium)
                if let source, source != name {
                    Text(verbatim: source).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                if status != .active {
                    Text(status.label(issue: client.credentialIssue(account.fieldID)))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("component-account-" + account.fieldID)
        }
        .task(id: target) {
            review = nil
            testResult = nil
            testing = false
            failed = false
            guard expanded, case .workspace(let workspaceID) = access else { return }
            do {
                let result = try await client.accountReview(account, workspace: workspaceID, at: revision)
                guard !Task.isCancelled else { return }
                review = result
            } catch { if !Task.isCancelled { failed = true } }
        }
        .task(id: testing) {
            guard testing, let review else { return }
            defer { testing = false }
            do {
                let result = try await client.testCredential(review)
                guard !Task.isCancelled, review == self.review else { return }
                testResult = result
            }
            catch { if !Task.isCancelled { testResult = .failed } }
        }
        .onChange(of: expanded) { if !expanded { testing = false } }
        .managementFocusRestore(coveredBy: editing != nil)
        .preference(key: SettingsBusyKey.self, value: editing != nil || testing)
        .sheet(item: $editing) { edit in
            ReplaceComponentHTTPToken(workspace: workspace, client: client, review: edit.review)
        }
    }

    @ViewBuilder private var controls: some View {
        if let review, review.allowsReplacement && review.status == .connected {
            Button(L10n.text("Test connection")) {
                testResult = nil
                testing = true
            }.disabled(testing).accessibilityIdentifier("test-component-account-" + account.fieldID)
            if testing { ProgressView().controlSize(.small) }
        }
        if let installation, !installation.flag("invalid"), !installation.flag("incompatible") {
            if let review, review.legacyHTTP, review.allowsReplacement {
                Button(L10n.text("Replace credential…")) { editing = TokenEdit(review: review) }
                    .disabled(testing || client.busy || client.revision != review.revision)
                    .accessibilityIdentifier("account-replace-token-" + account.fieldID)
            } else if directoryVersion == nil, account.allowsCredentialReplacement,
                      review?.allowsReplacement == true || (access == .legacy && workspace.componentAccountChannel == .local) {
                ReplaceComponentAccount(workspace: workspace, client: client, revision: revision,
                                        item: installation, account: account).disabled(testing)
            }
        }
        if let directoryVersion {
            if directoryVersion == 1, case .workspace(let id) = access, let connection = UUID(uuidString: account.fieldID) {
                Button(L10n.text("Manage connection…")) {
                    guard workspace.currentWorkspaceID == id, workspace.isConnected, !workspace.hasPendingTransition,
                          client.revision == revision, client.connections.contains(account) else { return }
                    navigation?.open(id, connection)
                }
                    .disabled(navigation == nil || !workspace.isConnected || workspace.hasPendingTransition || testing)
                    .accessibilityIdentifier("manage-account-" + account.fieldID)
            } else {
                Text(L10n.text("Update Aides to manage this connection.")).foregroundStyle(DesktopSecondary())
            }
        } else {
            Button(L10n.text("Disconnect"), role: .destructive, action: disconnect)
        }
    }
}
