import AidesCore
import SwiftUI

/// A new login only replaces a credential. Each former binding remains off
/// until the owner reviews the host's fresh comparison and opts in.
struct AccountRecoveryControls: View {
    let workspace: Workspace
    let client: ComponentClient
    let workspaceID: UUID
    let revision: Int
    let account: WorkspaceAccountSummary
    let connection: AccountConnectionSummary
    let completion: () -> Void
    let presentEditor: ((AccountEditorSession) -> Void)?
    var impactInProgress: Binding<Bool> = .constant(false)
    var flowPresented: (Bool) -> Void = { _ in }
    let accountTitle: String

    @ViewState private var reviewing = false
    @ViewState private var confirming = false
    @ViewState private var checking = false
    @ViewState private var warning: String?
    @ViewState private var impact: ComponentJSON?

    private var item: ComponentJSON? {
        client.installations.first { $0.fieldID == connection.installation.uuidString &&
            !$0.flag("invalid") && !$0.flag("incompatible") }
    }

    private var current: ComponentJSON? {
        client.connections.first { $0.fieldID == connection.id.uuidString && $0.allowsCredentialReplacement }
    }

    private var nextcloudRecovery: Bool {
        account.provider == "Nextcloud" && connection.canReconnectNextcloud &&
            !client.connections.contains { $0.fieldID == connection.id.uuidString }
    }

    private var impactMessage: String {
        guard let impact else { return "" }
        let drafts = impact["drafts"]?.intValue ?? 0
        let references = impact["remoteReferences"]?.intValue ?? 0
        let reviews = impact["reviews"]?.intValue ?? 0
        let checkpoints = impact["checkpoints"]?.intValue ?? 0
        let submissions = impact["submissions"]?.intValue ?? 0
        let summary = L10n.text("Replacing this credential stops its rules and clears local drafts (\(drafts)), remote references (\(references)), submission records (\(submissions)), sync checkpoints (\(checkpoints)) and reviews (\(reviews)). It leaves provider originals untouched.")
        let resources = impact["resourceSelections"]?.intValue ?? 0
        let notice = resources > 0 ? L10n.text("Resource selections to clear: \(resources)") : ""
        let rules = connection.bindings.flatMap { binding in
            binding.rules.enumerated().map { index, id in
                let name = binding.ruleNames.indices.contains(index) ? binding.ruleNames[index] : ""
                return (name.isEmpty ? id.accountTag : name) + " (" + binding.areaName + ")"
            }
        }
        let affected = rules.isEmpty ? "" : ccText("Automations", "自动化") + "\n" + rules.joined(separator: "\n")
        return [accountTitle, connection.reviewLabel(in: account.connections), workspace.accountDevices, summary, affected, notice]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private func openEditor(replacingCredential: Bool) {
        guard let presentEditor, let item, client.revision == revision, !client.busy,
              item.canJoinArea, !account.paused, !connection.paused, connection.status != .paused,
              connection.custodyUnavailable != true, !connection.pendingRecovery,
              replacingCredential ? (impact != nil && (connection.canReauthorize || current != nil))
                                    : (!connection.canReauthorize && current == nil)
        else {
            warning = L10n.text("Access changed or the host is unavailable. Close and review again.")
            return
        }
        let target = AccountConnectTarget(item: item, entry: .object(["id": .string(connection.entry)]), revision: revision)
        let recover = connection.canReauthorize || nextcloudRecovery
        presentEditor(.init(target: target, replacing: current,
                            recovery: recover ? connection.id : nil,
                            label: recover ? connection.name : nil))
    }

    private func checkImpact() {
        guard !checking, !impactInProgress.wrappedValue else { return }
        warning = nil
        impact = nil
        checking = true
        impactInProgress.wrappedValue = true
        Task {
            defer { checking = false; impactInProgress.wrappedValue = false }
            do {
                let result = try await client.reauthorizationImpact(workspace: workspaceID, revision: revision,
                                                                    account: account, connection: connection)
                guard client.revision == revision, !Task.isCancelled else { return }
                impact = result
                confirming = true
            } catch { warning = L10n.text("Access changed or the host is unavailable. Close and review again.") }
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            if item?.canJoinArea != true {
                Text(L10n.text("The original component is unavailable. Check its installation and reload."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            } else if nextcloudRecovery {
                Button(ccText("Reconnect to Nextcloud…", "重新连接 Nextcloud…")) {
                    guard nextcloudRecovery else { return }
                    openEditor(replacingCredential: false)
                }
                .accessibilityIdentifier("nextcloud-reconnect-" + connection.id.uuidString)
                Text(ccText("Sign in with the same account and choose resources again. Previous bindings stay off.",
                            "请使用同一账户登录并重新选择资源。原绑定保持关闭。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            } else if connection.isNextcloud {
                Text(ccText("Disconnect this connection before signing in again or changing its permissions.",
                            "如需重新登录或更改权限，请先断开此连接。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            } else if connection.status == .reauthorizationRequired && connection.credentialIssue == .notConfigured {
                Text(ExternalServiceState.notConfigured.message)
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            } else if connection.pendingRecovery {
                Button(L10n.text("Review previous access…")) { reviewing = true }
                    .focusable(true, interactions: .activate)
                    .accessibilityValue(Text(verbatim: connection.reviewLabel(in: account.connections)))
                    .accessibilityIdentifier("account-review-" + connection.id.uuidString)
            } else if connection.canReauthorize {
                Button(L10n.text("Reauthorize connection…")) { checkImpact() }
                    .focusable(true, interactions: .activate)
                    .accessibilityValue(Text(verbatim: connection.reviewLabel(in: account.connections)))
                    .accessibilityIdentifier("account-reauthorize-" + connection.id.uuidString)
                Text(L10n.text("Sign in with the same account. Choose which access to restore after signing in."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            } else if current != nil {
                Button(L10n.text("Replace credential…")) { checkImpact() }
                Text(L10n.text("After replacing this credential, set up access again for each area."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            } else if connection.status == .disconnected || connection.status == .reauthorizationRequired {
                Button(L10n.text("Create separate connection…")) { openEditor(replacingCredential: false) }
                Text(L10n.text("The provider cannot verify the original identity. Set up access again for each area."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            if checking { ProgressView().controlSize(.small) }
            if let warning { Text(warning).desktopUIFont(.caption).foregroundStyle(DesktopWarning()) }
        }
        .onChange(of: confirming || reviewing) { _, active in flowPresented(active) }
        .preference(key: SettingsBusyKey.self, value: checking || confirming || reviewing)
        .managementFocusRestore(coveredBy: confirming || reviewing)
        .alert(L10n.text("Replace access for this connection?"),isPresented:$confirming) {
            Button(L10n.text("Cancel"),role:.cancel) {}
            Button(L10n.text("Continue to sign-in"), role: .destructive) { openEditor(replacingCredential: true) }
        } message: {
            Text(impactMessage)
        }
        .disabled(checking || impactInProgress.wrappedValue || account.paused || connection.paused ||
                  connection.status == .paused || connection.custodyUnavailable == true || client.busy || client.revision != revision || item == nil)
        .sheet(isPresented:$reviewing,onDismiss:completion) {
            AccountRecoveryReview(client:client,revision:revision,account:account,connection:connection,
                                  accountTitle: accountTitle, devices: workspace.accountDevices)
                .id(connection.id)
        }
    }
}

/// A server receipt authorizes only the displayed bindings for this connection.
/// A changed or removed binding must never be restored by a stale selection.
struct AccountRestoreSelection {
    let offered: Set<UUID>

    init(_ preview: ComponentJSON, connection: AccountConnectionSummary) throws {
        guard preview.flag("verified"), let rows = preview["choices"]?.arrayValue,
              connection.pendingRecovery, connection.status == .active, !connection.paused,
              connection.custodyUnavailable != true else { throw ServerError.invalidResponse }
        var ids = Set<UUID>(), allowed = Set<UUID>()
        for row in rows {
            guard let id = UUID(uuidString: row.fieldID), ids.insert(id).inserted else { throw ServerError.invalidResponse }
            if row.text("reason") == "available" {
                guard let binding = connection.bindings.first(where: { $0.id == id }),
                      UUID(uuidString: row.text("area")) == binding.area, !binding.enabled
                else { throw ServerError.invalidResponse }
                allowed.insert(id)
            }
        }
        offered = allowed
    }

    func fields(for selected: Set<UUID>) throws -> ComponentJSON {
        guard selected.isSubset(of: offered) else { throw ServerError.invalidResponse }
        return .array(selected.map { .string($0.uuidString) })
    }
}

private struct AccountRecoveryReview: View {
    let client: ComponentClient
    let revision: Int
    let account: WorkspaceAccountSummary
    let connection: AccountConnectionSummary
    let accountTitle: String
    let devices: String

    @Environment(\.dismiss) private var dismiss
    @ViewState private var preview: ComponentJSON?
    @ViewState private var selected = Set<UUID>()
    @ViewState private var selection: AccountRestoreSelection?
    @ViewState private var saving = false
    @ViewState private var failed = false

    private var payload: ComponentClient.Payload? {
        guard let workspace = client.catalog?["workspaceID"], client.revision == revision else { return nil }
        return ["connection":.string(connection.id.uuidString),"workspaceID":workspace,
                "hostCapabilities":HostCapability.advertisement]
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    DesktopSectionHeader(L10n.text("Review previous access"))
                    Text(verbatim: accountTitle).desktopUIFont(.body, weight: .medium)
                    Text(verbatim: connection.reviewLabel(in: account.connections)).desktopUIFont(.callout)
                    Text(verbatim: devices).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    Text(L10n.text("Only selected bindings will resume. Rules and pending actions stay off."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    if failed {
                        Text(L10n.text("Access changed or the host is unavailable. Close and review again."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    } else if let preview {
                        if !preview.strings("added").isEmpty {
                            Text(L10n.text("New permissions: \(connection.scopeSummary(preview.strings("added")))"))
                        }
                        if !preview.strings("lost").isEmpty {
                            Text(L10n.text("Permissions removed: \(connection.scopeSummary(preview.strings("lost")))"))
                        }
                        if preview.items("choices").isEmpty {
                            Text(L10n.text("No previous bindings to restore."))
                        }
                        ForEach(preview.items("choices"),id:\.fieldID) { row in choice(row) }
                    } else { ProgressView().controlSize(.small) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            }.disabled(saving)
            Divider()
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(selected.isEmpty ? L10n.text("Leave all off") : L10n.text("Restore selected")) {
                    guard !saving else { return }
                    saving = true
                    Task { await save() }
                }.buttonStyle(.desktopFlatProminent)
                .disabled(selection == nil || failed || payload == nil)
                .accessibilityIdentifier("account-restore-selected")
            }.disabled(saving)
        }
        .padding(16)
        .accountPanel(width: 540, height: 480)
        .desktopUIFont(.body)
        .interactiveDismissDisabled(saving)
        // Neither “Leave all off” nor “Restore selected” is an implicit exit.
        .modalBackdropDismiss(disabled: saving || (selection != nil && !failed && payload != nil))
        .task(id:revision) {
            preview = nil
            selection = nil
            selected.removeAll()
            do {
                guard var fields = payload else { throw ServerError.invalidResponse }
                fields["revision"] = .number(Double(revision))
                let response = try await client.request("recoveryPreview",fields)
                try Task.checkCancellation()
                selection = try AccountRestoreSelection(response, connection: connection)
                preview = response
                failed = false
            } catch { if !Task.isCancelled { failed = true } }
        }
    }

    @ViewBuilder private func choice(_ row: ComponentJSON) -> some View {
        if let id = UUID(uuidString:row.fieldID), let binding = connection.bindings.first(where:{ $0.id == id }) {
            let duplicate = connection.bindings.contains { $0.id != id && $0.areaName == binding.areaName && $0.name == binding.name }
            let area = binding.areaName.isEmpty ? binding.area.accountTag : binding.areaName
            let label = area + "\n" + binding.name + (duplicate ? " #" + id.accountTag : "")
            if selection?.offered.contains(id) == true {
                Toggle(isOn:Binding(get:{ selected.contains(id) },set:{ active in
                    if active { selected.insert(id) } else { selected.remove(id) }
                })) {
                    VStack(alignment:.leading) {
                        Text(verbatim:label)
                        Text(verbatim:binding.operations.joined(separator:", ")).desktopUIFont(.caption)
                    }
                }.toggleStyle(.switch)
                .accessibilityIdentifier("account-restore-" + id.uuidString)
            } else {
                Text(verbatim:label)
                Text(reason(row.text("reason"))).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        } else { Text(L10n.text("Binding removed or changed.")).foregroundStyle(DesktopSecondary()) }
    }

    private func reason(_ value: String) -> String {
        switch value {
        case "disabled": L10n.text("This binding was turned off.")
        case "resource": L10n.text("Select the local resource again.")
        case "scope": L10n.text("The new grant does not cover all previous actions.")
        default: L10n.text("Binding removed or changed.")
        }
    }

    private func save() async {
        defer { saving = false }
        do {
            guard var fields = payload, let selection else { throw ServerError.invalidResponse }
            fields["bindings"] = try selection.fields(for: selected)
            let result = try await client.change("restoreBindings",fields,at:revision)
            guard result["restored"]?.intValue == selected.count else { throw ServerError.invalidResponse }
            dismiss()
        } catch { failed = true }
    }
}
