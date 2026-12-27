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

    /// Titles come from the reviewed directory, never a later authorization.
    func receiptLabels(_ receipt: AccountActionReceipt) -> AccountReceiptLabels {
        let targets = Set(receipt.results.map(\.connection))
        guard receipt.local == (remove ? .removed : .disconnected),
              !targets.isEmpty, targets.count == receipt.results.count,
              targets.isSubset(of: Set(choices.map(\.id))) else { return .init() }
        if case .all = target, targets.count != choices.count { return .init() }
        var connections = [UUID: String]()
        for row in choices where targets.contains(row.id) {
            connections[row.id] = row.reviewLabel(in: account.connections)
        }
        return .init(account: account.managementLabel(in: directory.accounts), connections: connections)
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

struct AccountReceiptLabels {
    var account: String?
    var connections = [UUID: String]()
    var isEmpty: Bool { connections.isEmpty }
}

/// Transient presentation state for one Accounts pane. No names are persisted
/// in a receipt. Reloads can confirm its scope but never supply a new title.
struct AccountReceiptTitles {
    private struct Review {
        let workspace: UUID
        let account: UUID
        let local: AccountActionReceipt.Local
        let titles: AccountReceiptLabels

        func matches(_ receipt: AccountActionReceipt) -> Bool {
            receipt.local == local && receipt.results.count == titles.connections.count &&
                Set(receipt.results.map(\.connection)) == Set(titles.connections.keys)
        }
    }
    private var reviews = [UUID: Review]()

    mutating func record(_ receipt: AccountActionReceipt, reviewed request: AccountRetirementRequest) {
        // The view calls this only after checking the server's preview ID and
        // exact selected set. A removal erases earlier titles for these links.
        reviews = reviews.filter { _, review in
            review.local == .disconnected &&
                (receipt.local != .removed || !receipt.results.contains { review.titles.connections[$0.connection] != nil })
        }
        let labels = request.receiptLabels(receipt)
        guard !labels.isEmpty else { reviews[receipt.id] = nil; return }
        reviews[receipt.id] = Review(workspace: request.directory.workspaceID, account: request.account.id,
                                     local: receipt.local, titles: labels)
    }

    func labels(_ receipt: AccountActionReceipt, workspace: UUID) -> AccountReceiptLabels {
        guard let review = reviews[receipt.id], review.workspace == workspace, review.matches(receipt) else { return .init() }
        return review.titles
    }

    mutating func dismiss(_ receipt: AccountActionReceipt) {
        if receipt.local == .removed { reviews[receipt.id] = nil }
    }

    mutating func reconcile(_ receipts: [AccountActionReceipt], directory: WorkspaceAccountDirectory) {
        let rows = Dictionary(grouping: receipts, by: \.id)
        reviews = reviews.filter { id, review in
            guard review.workspace == directory.workspaceID, let matches = rows[id], matches.count == 1,
                  let receipt = matches.first, review.matches(receipt) else { return false }
            if review.local == .removed { return true }
            guard let owner = directory.accounts.first(where: { $0.id == review.account }) else { return false }
            let disconnected = Set(owner.connections.filter { $0.status == .disconnected }.map(\.id))
            return disconnected.isSuperset(of: review.titles.connections.keys)
        }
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
    private enum Failure { case preview, submission }
    @ViewState private var failure: Failure?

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
                    if case .installation = request.target, review == nil, failure == nil {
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
                                let duplicate = passwords.contains { $0.connection != password.connection &&
                                    $0.name == password.name && $0.entry == password.entry && $0.name == password.name }
                                SettingsDetail(NextcloudCopy.title(password.entry),
                                               value: password.name + (duplicate ? " #" + password.connection.accountTag : ""))
                            }
                            Text(ccText("If Nextcloud cannot confirm revocation, remove the app password in its Security settings.",
                                        "若 Nextcloud 未确认撤销，请到其安全设置中移除对应的应用密码。"))
                                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        }
                        Divider()
                        AccountImpactSummary(impact: review.impact, remove: request.remove)
                        if selected.contains(where: { MicrosoftGrant($0) != nil }) { MicrosoftAccountNotice() }
                    }
                    if failure == .preview {
                        Text(ccText("Could not verify the affected connections. No change was submitted. Close and reload the account.",
                                    "无法核实受影响的连接。未提交更改，请关闭窗口并重新加载账户。"))
                            .foregroundStyle(DesktopWarning())
                    } else if failure == .submission {
                        Text(L10n.text("This action could not be confirmed. Close this window, reload and check recent receipts before trying again."))
                            .foregroundStyle(DesktopWarning())
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            SettingsActions(alignment: .trailing) {
                if working { ProgressView().controlSize(.small) }
                Button(failure != nil ? L10n.text("Close") : L10n.text("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(working)
                    .accessibilityIdentifier("account-retirement-cancel")
                if failure == nil, let review {
                    if case .installation = request.target {
                        Button(ccText("Change selection", "重新选择")) {
                            self.review = nil
                            xeroRevocationPreview = nil
                        }.disabled(working)
                    }
                    Button(request.remove ? L10n.text("Remove permanently") : L10n.text("Disconnect"), role: .destructive) {
                        confirm(review)
                    }
                    .disabled(working)
                    .accessibilityIdentifier("account-confirm-retirement")
                } else if failure == nil, case .installation = request.target {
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
        // A loaded impact is the final disconnect/remove decision. An
        // in-progress preview with no explicit selection is read-only.
        .modalBackdropDismiss(disabled: review != nil || (!selection.isEmpty && failure == nil))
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
                      expected.contains { $0.id == password.connection && $0.entry == password.entry && $0.name == password.name }
                  }) else { throw ServerError.invalidResponse }
            guard result.impact.matchesXero(selected, connections: client.connections) else {
                throw ServerError.invalidResponse
            }
            xeroRevocationPreview = nil
            review = result
        } catch { failure = .preview }
    }

    private func confirm(_ reviewed: AccountActionReview) {
        guard !working, failure == nil else { return }
        let consent = xeroRevocationPreview
        working = true
        Task {
            defer { working = false }
            do {
                let result = try await client.confirm(reviewed, xeroRevocationPreview: consent)
                let targets = request.choices.filter { reviewed.scope.connections?.contains($0.id) ?? true }
                guard Set(result.results.map(\.connection)) == Set(targets.map(\.id)) else { throw ServerError.invalidResponse }
                completion(result)
                dismiss()
            } catch {
                review = nil
                failure = .submission
            }
        }
    }
}

extension AccountImpact {
    var cleanupCounts: [(title: String, count: Int)] {
        [(ccText("Local drafts", "本地草稿"), drafts),
         (ccText("Remote draft references", "远端草稿引用"), remoteReferences),
         (ccText("Submission records", "提交记录"), submissions),
         (ccText("Sync checkpoints", "同步检查点"), checkpoints),
         (ccText("Pending approvals", "待处理审批"), reviews)].filter { $0.1 > 0 }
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
            SettingsDetail(L10n.text("Components (\(impact.components.count))"), value: names(impact.components))
            SettingsDetail(L10n.text("Areas (\(impact.areas.count))"), value: names(impact.areas))
            SettingsDetail(ccText("Connections", "连接"), value: String(impact.connections))
            SettingsDetail(ccText("Area bindings", "领域绑定"), value: String(impact.bindings))
            SettingsDetail(ccText("Automations", "自动化"), value: String(impact.plans))
            if let count = impact.resourceSelections, count > 0 {
                SettingsDetail(ccText("Bindings losing resource selections", "将清除资源选择的绑定"), value: String(count))
            }
            Text(L10n.text("Data to clear")).desktopUIFont(.body, weight: .semibold)
            let counts = impact.cleanupCounts
            if counts.isEmpty {
                Text(ccText("No draft, submission, sync or approval records to clear.", "没有要清理的草稿、提交、同步或审批记录。"))
                    .foregroundStyle(DesktopSecondary())
            } else {
                ForEach(counts.indices, id: \.self) { i in
                    SettingsDetail(counts[i].title, value: String(counts[i].count))
                }
            }
            Text(L10n.text("Independent workspace data and redacted receipts are kept. Provider accounts and cloud originals are not deleted."))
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
    var labels = AccountReceiptLabels()
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let account = labels.account {
                Text(verbatim: account).desktopUIFont(.body, weight: .semibold)
            }
            Text(receipt.local == .removed ? L10n.text("Removed from Aides.") : L10n.text("Disconnected on the workspace host."))
                .desktopUIFont(.body, weight: .medium)
            if receipt.cleanupPending {
                Text(L10n.text("Credential cleanup is incomplete. Access is blocked.")).foregroundStyle(DesktopWarning())
                Button(L10n.text("Retry credential cleanup"), action: retry)
                    .accessibilityIdentifier("account-retry-cleanup")
            }
            ForEach(receipt.results, id: \.connection) { result in
                VStack(alignment: .leading, spacing: 3) {
                    let title = labels.connections[result.connection] ??
                        ccText("Connection #\(result.connection.accountTag)", "连接 #\(result.connection.accountTag)")
                    if title != labels.account || receipt.results.count > 1 {
                        Text(verbatim: title).desktopUIFont(.callout, weight: .medium)
                    }
                    Text(verbatim: result.revocationLabel).desktopUIFont(.callout)
                }.accessibilityElement(children: .combine)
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
