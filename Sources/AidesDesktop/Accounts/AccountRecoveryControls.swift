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
    var impactInProgress: Binding<Bool> = .constant(false)
    var flowPresented: (Bool) -> Void = { _ in }

    @ViewState private var editing = false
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
        return [connection.reviewLabel, summary, notice].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private func checkImpact() {
        guard !checking, !impactInProgress.wrappedValue else { return }
        warning = nil
        checking = true
        impactInProgress.wrappedValue = true
        Task {
            defer { checking = false; impactInProgress.wrappedValue = false }
            do {
                let result = try await client.reauthorizationImpact(workspace: workspaceID, revision: revision,
                                                                    account: account, connection: connection)
                impact = result
                confirming = true
            } catch { warning = L10n.text("Access changed or the host is unavailable. Close and review again.") }
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            if connection.status == .reauthorizationRequired && connection.credentialIssue == .notConfigured {
                Text(ExternalServiceState.notConfigured.message)
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            } else if connection.pendingRecovery {
                Button(L10n.text("Review previous access…")) { reviewing = true }
                    .focusable(true, interactions: .activate)
                    .accessibilityValue(Text(verbatim: connection.reviewLabel))
                    .accessibilityIdentifier("account-review-" + connection.id.uuidString)
            } else if connection.canReauthorize {
                Button(L10n.text("Reauthorize connection…")) { checkImpact() }
                    .focusable(true, interactions: .activate)
                    .accessibilityValue(Text(verbatim: connection.reviewLabel))
                    .accessibilityIdentifier("account-reauthorize-" + connection.id.uuidString)
                Text(L10n.text("Sign in with the same account. Choose which access to restore after signing in."))
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
            } else if current != nil {
                Button(L10n.text("Replace credential…")) { checkImpact() }
                Text(L10n.text("After replacing this credential, set up access again for each area."))
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
            } else if connection.status == .disconnected || connection.status == .reauthorizationRequired {
                Button(L10n.text("Create separate connection…")) { editing = true }
                Text(L10n.text("The provider cannot verify the original identity. Set up access again for each area."))
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
            }
            if checking { ProgressView().controlSize(.small) }
            if let warning { Text(warning).desktopUIFont(.caption).foregroundStyle(DesktopWarning()) }
        }
        .onChange(of: confirming || editing || reviewing) { _, active in flowPresented(active) }
        .alert(L10n.text("Replace access for this connection?"),isPresented:$confirming) {
            Button(L10n.text("Cancel"),role:.cancel) {}
            Button(L10n.text("Continue to sign-in")) { editing = true }
        } message: {
            Text(impactMessage)
        }
        .disabled(checking || impactInProgress.wrappedValue || account.paused || connection.paused ||
                  connection.status == .paused || client.busy || client.revision != revision || item == nil)
        .sheet(isPresented:$editing,onDismiss:completion) {
            if let item {
                ComponentAccountEditor(workspace:workspace,client:client,revision:revision,item:item,
                    entry:.object(["id":.string(connection.entry)]),replacing:current,
                    reauthorizeConnection:connection.canReauthorize ? connection.id : nil,
                    reauthorizationLabel:connection.canReauthorize ? connection.name : nil)
            }
        }
        .sheet(isPresented:$reviewing,onDismiss:completion) {
            AccountRecoveryReview(client:client,revision:revision,account:account,connection:connection)
                .id(connection.id)
        }
    }
}

private struct AccountRecoveryReview: View {
    let client: ComponentClient
    let revision: Int
    let account: WorkspaceAccountSummary
    let connection: AccountConnectionSummary

    @Environment(\.dismiss) private var dismiss
    @ViewState private var preview: ComponentJSON?
    @ViewState private var selected = Set<UUID>()
    @ViewState private var saving = false
    @ViewState private var failed = false

    private var payload: ComponentClient.Payload? {
        guard let workspace = client.catalog?["workspaceID"], client.revision == revision else { return nil }
        return ["connection":.string(connection.id.uuidString),"workspaceID":workspace,
                "hostCapabilities":HostCapability.advertisement]
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(L10n.text("Review previous access")).desktopUIFont(.title2)
            Text(verbatim:[account.name,connection.component,connection.name].joined(separator:" · "))
                .desktopUIFont(.callout)
            Text(L10n.text("Only selected bindings will resume. Rules and pending actions stay off."))
                .desktopUIFont(.callout).foregroundStyle(.secondary)
            if failed {
                Text(L10n.text("Access changed or the host is unavailable. Close and review again."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            } else if let preview {
                ScrollView {
                    VStack(alignment:.leading,spacing:10) {
                        if !preview.strings("added").isEmpty {
                            Text(L10n.text("New permissions: \(connection.scopeSummary(preview.strings("added")))"))
                        }
                        if !preview.strings("lost").isEmpty {
                            Text(L10n.text("Permissions removed: \(connection.scopeSummary(preview.strings("lost")))"))
                        }
                        if preview.items("choices").isEmpty {
                            Text(L10n.text("No previous bindings to restore."))
                        }
                        ForEach(preview.items("choices"),id:\.fieldID) { row in
                            choice(row)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }.disabled(saving)
            } else { ProgressView().controlSize(.small) }
            HStack {
                Button(L10n.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(selected.isEmpty ? L10n.text("Leave all off") : L10n.text("Restore selected")) {
                    saving = true
                    Task { await save() }
                }.disabled(preview == nil || failed || payload == nil)
            }.disabled(saving)
        }
        .padding(20).frame(width:470,height:380).desktopUIFont(.body)
        .interactiveDismissDisabled(saving)
        .task(id:revision) {
            preview = nil
            selected.removeAll()
            do {
                guard var fields = payload else { throw ServerError.invalidResponse }
                fields["revision"] = .number(Double(revision))
                let response = try await client.request("recoveryPreview",fields)
                guard response.flag("verified"), response["choices"]?.arrayValue != nil else {
                    throw ServerError.invalidResponse
                }
                preview = response
                failed = false
            } catch { if !Task.isCancelled { failed = true } }
        }
    }

    @ViewBuilder private func choice(_ row: ComponentJSON) -> some View {
        if let id = UUID(uuidString:row.fieldID), let binding = connection.bindings.first(where:{ $0.id == id }) {
            let label = [binding.areaName,binding.name].joined(separator:" · ")
            if row.text("reason") == "available" {
                Toggle(isOn:Binding(get:{ selected.contains(id) },set:{ active in
                    if active { selected.insert(id) } else { selected.remove(id) }
                })) {
                    VStack(alignment:.leading) {
                        Text(verbatim:label)
                        Text(verbatim:binding.operations.joined(separator:", ")).desktopUIFont(.caption)
                    }
                }.toggleStyle(.switch)
            } else {
                Text(verbatim:label)
                Text(reason(row.text("reason"))).desktopUIFont(.caption).foregroundStyle(.secondary)
            }
        } else { Text(L10n.text("Binding removed or changed.")).foregroundStyle(.secondary) }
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
            guard var fields = payload else { throw ServerError.invalidResponse }
            fields["bindings"] = .array(selected.map { .string($0.uuidString) })
            _ = try await client.change("restoreBindings",fields,at:revision)
            dismiss()
        } catch { failed = true }
    }
}
