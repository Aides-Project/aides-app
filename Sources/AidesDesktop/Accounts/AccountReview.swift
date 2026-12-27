import AidesCore
import SwiftUI

struct AccountRetirementRequest: Identifiable {
    let id = UUID()
    let directory: WorkspaceAccountDirectory
    let account: WorkspaceAccountSummary
    let target: Target
    let remove: Bool

    enum Target {
        case all
        case connection(UUID)
        case installation(UUID)
    }

    var choices: [AccountConnectionSummary] {
        switch target {
        case .all: account.connections
        case .connection(let id): account.connections.filter { $0.id == id }
        case .installation(let id): account.connections(in: id).filter { $0.status != .disconnected }
        }
    }

    func scope(selection: Set<UUID>) -> AccountActionScope? {
        let ids: [UUID]?
        switch target {
        case .all: ids = nil
        case .connection(let id):
            guard choices.count == 1 else { return nil }
            ids = [id]
        case .installation(let id):
            guard !remove, let selected = account.selectedConnections(in: id, ids: selection) else { return nil }
            ids = selected
        }
        return AccountActionScope(workspace: directory.workspaceID, revision: directory.revision,
                                  account: account.id, connections: ids)
    }
}

struct AccountReviewSheet: View {
    let request: AccountRetirementRequest
    let client: ComponentClient
    var devices: String? = nil
    let completion: (AccountActionReceipt) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var selection = Set<UUID>()
    @ViewState private var review: AccountActionReview?
    @ViewState private var xeroRevocationPreview: UUID?
    @ViewState private var working = false
    @ViewState private var failed = false

    private var title: String {
        if request.remove {
            if case .all = request.target { return L10n.text("Permanently remove account from Aides?") }
            return L10n.text("Permanently remove connection from Aides?")
        }
        switch request.target {
        case .all: return L10n.text("Disconnect all connections?")
        case .installation: return L10n.text("Disconnect only this component?")
        case .connection: return L10n.text("Disconnect this connection?")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).desktopUIFont(.title3, weight: .semibold).accessibilityAddTraits(.isHeader)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: request.account.managementLabel(in: request.directory.accounts)).desktopUIFont(.body)
                        .fixedSize(horizontal: false, vertical: true)
                    if let devices {
                        Text(verbatim: devices).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                    if case .installation = request.target, review == nil, !failed {
                        Text(L10n.text("Select connections to disconnect. Other installations and accounts stay connected."))
                        ForEach(request.choices) { row in
                            Toggle(isOn: Binding(get: { selection.contains(row.id) }, set: { enabled in
                                if enabled { selection.insert(row.id) } else { selection.remove(row.id) }
                            })) {
                                connectionSummary(row)
                            }
                            .toggleStyle(.checkbox)
                            .accessibilityIdentifier("account-disconnect-select-" + row.id.uuidString)
                            .disabled(working)
                        }
                    }
                    if let review {
                        let selected = request.choices.filter { review.scope.connections?.contains($0.id) ?? true }
                        ForEach(selected) { row in
                            connectionSummary(row)
                        }
                        XeroRetirementNotice(impact: review.impact, confirmedPreview: $xeroRevocationPreview)
                            .disabled(working)
                        if let passwords = review.impact.nextcloud, !passwords.isEmpty {
                            Text(ccText("After disconnecting locally, Aides will ask Nextcloud to revoke these separate app passwords.",
                                        "在本地断开后，Aides 会请求 Nextcloud 撤销以下独立应用密码。"))
                            ForEach(passwords, id: \.connection) { password in
                                Text(verbatim: [NextcloudCopy.title(password.entry), password.name, password.connection.accountTag]
                                    .joined(separator: " · "))
                            }
                            Text(ccText("If Nextcloud cannot confirm revocation, remove the app password in its Security settings.",
                                        "若 Nextcloud 未确认撤销，请到其安全设置中移除对应的应用密码。"))
                                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        }
                        Divider()
                        AccountImpactSummary(impact: review.impact, remove: request.remove)
                        if selected.contains(where: { MicrosoftGrant($0) != nil }) { MicrosoftAccountNotice() }
                    }
                    if failed {
                        Text(L10n.text("This action could not be confirmed. Close this window, reload and check recent receipts before trying again."))
                            .foregroundStyle(DesktopWarning())
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            SettingsActions(alignment: .trailing) {
                if working { ProgressView().controlSize(.small) }
                Button(failed ? L10n.text("Close") : L10n.text("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(working)
                    .accessibilityIdentifier("account-retirement-cancel")
                if !failed, let review {
                    Button(request.remove ? L10n.text("Remove permanently") : L10n.text("Disconnect"), role: .destructive) {
                        confirm(review)
                    }
                    .disabled(working)
                    .accessibilityIdentifier("account-confirm-retirement")
                } else if !failed, case .installation = request.target {
                    Button(L10n.text("Review changes")) { Task { await preview() } }
                        .disabled(working || selection.isEmpty)
                        .buttonStyle(.desktopFlatProminent)
                }
            }
        }
        .padding(14)
        .accountPanel(width: 540, height: 580)
        .buttonStyle(.desktopFlat)
        .interactiveDismissDisabled(working)
        .task {
            if case .installation = request.target { return }
            await preview()
        }
    }

    private func connectionSummary(_ row: AccountConnectionSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: row.reviewLabel(in: request.account.connections)).desktopUIFont(.body, weight: .medium)
            if let purpose = row.purpose(in: client.installations) {
                Text(verbatim: purpose).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            Text(verbatim: row.accessLabel).desktopUIFont(.callout)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func preview() async {
        guard !working, let scope = request.scope(selection: selection) else { return }
        working = true
        defer { working = false }
        do {
            let result = try await client.impact(for: scope, remove: request.remove)
            guard !Task.isCancelled, client.revision == scope.revision, result.impact.connections == (scope.connections?.count ?? request.choices.count) else {
                throw ServerError.invalidResponse
            }
            let selected = request.choices.filter { scope.connections?.contains($0.id) ?? true }
            let expected = selected.filter { row in
                row.isNextcloud && client.connections.contains { $0.fieldID == row.id.uuidString }
            }
            let affected = result.impact.nextcloud ?? []
            guard Set(expected.map(\.id)) == Set(affected.map(\.connection)),
                  affected.allSatisfy({ password in
                      expected.contains { $0.id == password.connection && $0.entry == password.entry }
                  }) else { throw ServerError.invalidResponse }
            guard result.impact.matchesXero(selected, connections: client.connections) else {
                throw ServerError.invalidResponse
            }
            xeroRevocationPreview = nil
            review = result
        } catch { failed = true }
    }

    private func confirm(_ reviewed: AccountActionReview) {
        guard !working, !failed else { return }
        let consent = xeroRevocationPreview
        working = true
        Task {
            defer { working = false }
            do {
                let result = try await client.confirm(reviewed, xeroRevocationPreview: consent)
                completion(result)
                dismiss()
            } catch {
                review = nil
                failed = true
            }
        }
    }
}

struct AccountImpactSummary: View {
    let impact: AccountImpact
    let remove: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(remove
                ? L10n.text("Access stops. Aides will permanently delete the selected configuration and credentials.")
                : L10n.text("Access stops. Aides will clear the credentials and keep eligible settings for reconnection."))
            Text(L10n.text("Components (\(impact.components.count))") + " · " + names(impact.components))
            Text(L10n.text("Areas (\(impact.areas.count))") + " · " + names(impact.areas))
            Text(L10n.text("Connections \(impact.connections) · Bindings \(impact.bindings) · Automations \(impact.plans)"))
            Text(L10n.text("Data to clear")).desktopUIFont(.body, weight: .semibold)
            Text(L10n.text("Local drafts \(impact.drafts) · Remote draft references \(impact.remoteReferences) · Submission records \(impact.submissions) · Sync checkpoints \(impact.checkpoints) · Pending approvals \(impact.reviews)"))
            Text(L10n.text("Independent workspace data and redacted receipts are kept. Provider accounts and cloud originals are not deleted."))
            if let count = impact.resourceSelections, count > 0 {
                Text(L10n.text("Bindings that will need a new resource selection · \(count)"))
            }
            if impact.oauth > 0 {
                Text(L10n.text("Revoking access with the provider can also affect other grants from that provider."))
                    .foregroundStyle(DesktopWarning())
            }
            if impact.manual > 0 {
                Text(L10n.text("Revoke manually entered credentials with the provider."))
            }
        }
        .desktopUIFont(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func names(_ values: [String]) -> String {
        values.isEmpty ? L10n.text("None") : values.joined(separator: ", ")
    }
}

struct AccountReceiptView: View {
    let receipt: AccountActionReceipt
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(receipt.local == .removed ? L10n.text("Removed from Aides.") : L10n.text("Disconnected on the workspace host."))
                .desktopUIFont(.body, weight: .medium)
            ForEach(receipt.results, id: \.connection) { result in
                Text(verbatim: result.connection.accountTag + " · " + result.revocationLabel)
                    .desktopUIFont(.callout)
            }
            if receipt.cleanupPending {
                Text(L10n.text("Credential cleanup is incomplete. Access is blocked.")).foregroundStyle(DesktopWarning())
                Button(L10n.text("Retry credential cleanup"), action: retry)
                    .accessibilityIdentifier("account-retry-cleanup")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension AccountActionReceipt.Provider {
    var managementLabel: String {
        switch self {
        case .accepted: L10n.text("The provider accepted the revocation request.")
        case .unsupported: L10n.text("The provider does not support automatic revocation. Revoke access with the provider.")
        case .unconfirmed: L10n.text("Revocation is unconfirmed. Check access with the provider.")
        case .notRequested: L10n.text("No revocation request was sent to the provider.")
        case .manual: L10n.text("Revoke manually entered credentials with the provider.")
        }
    }
}

extension AccountActionReceipt.Outcome {
    var revocationLabel: String {
        if xero == true { return xeroLabel }
        guard nextcloud == true else { return provider.managementLabel }
        if provider == .accepted {
            return ccText("Nextcloud accepted the app password revocation.", "Nextcloud 已接受应用密码撤销请求。")
        }
        return ccText("Local access stopped. Remove this app password in Nextcloud Security settings.",
                      "本地访问已停止。请在 Nextcloud 安全设置中移除此应用密码。")
    }
}
