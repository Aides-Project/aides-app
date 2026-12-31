import AidesCore
import SwiftUI

/// Legacy HTTP accounts do not have a host-service declaration or scopes.
/// Only a new token goes to the host. The origin and installation cannot be edited.
struct ReplaceComponentHTTPToken: View {
    let workspace: Workspace
    let client: ComponentClient
    let review: ComponentAccountReview

    @ViewState private var token = ""
    @ViewState private var failed = false
    @ViewState private var discard = false
    @ViewState private var submitting = false
    @Environment(\.dismiss) private var dismiss

    var accountTitle: String {
        let account = review.account
        let peers = client.connections.filter {
            $0["installation"] == account["installation"] && $0["entry"] == account["entry"]
        }
        return client.sourceAccountTitle(account, in: peers)
    }

    private var current: Bool {
        workspace.componentAccountChannel != nil && workspace.currentWorkspaceID == review.workspace &&
            client.revision == review.revision && client.connections.contains(review.account) &&
            review.allowsReplacement && review.legacyHTTP
    }

    private var canSubmit: Bool {
        current && !client.busy && !failed && ComponentAccountReview.validHTTPToken(token)
    }

    private func requestClose() {
        guard !submitting, !discard else { return }
        if token.isEmpty { dismiss() } else { discard = true }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: accountTitle).desktopUIFont(.body, weight: .medium)
                        if let installation = client.installations.first(where: { $0["id"] == review.account["installation"] }) {
                            Text(verbatim: installation.componentName).desktopUIFont(.callout)
                        }
                        SettingsDetail(L10n.text("Service"), value: review.account.text("origin"))
                        Text(verbatim: workspace.accountDevices).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                } header: { DesktopSectionHeader(L10n.text("Replace credential")) }
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.text("Replacing this token stops the old connection and its automations in every Area. Bind the new connection and review permissions before resuming."))
                            .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                        if failed {
                            Text(L10n.text("Replacement was not confirmed. Reload to check the account before trying again."))
                                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        } else if !current && !submitting {
                            Text(L10n.text("Access changed or the host is unavailable. Close and review again."))
                                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        } else {
                            DesktopEditableField(L10n.text("Access token"), text: $token, secure: true)
                                .accessibilityIdentifier("replace-http-token")
                            if let issue = ComponentAccountReview.httpTokenIssue(token) {
                                Text(issue).desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                            }
                        }
                    }
                }
            }.formStyle(.desktopSettings).disabled(submitting)
            SettingsActions(alignment: .trailing) {
                Button(failed ? L10n.text("Done") : L10n.text("Cancel"), action: requestClose)
                    .keyboardShortcut(.cancelAction)
                if submitting {
                    ProgressView(L10n.text("Replacing credential…")).controlSize(.small)
                } else if !failed && current {
                    Button(L10n.text("Replace credential"), role: .destructive) { submitting = true }
                        .disabled(!canSubmit)
                }
            }.disabled(submitting)
        }
        .padding(12)
        .accountPanel(width: 520, height: 460)
        .managementFocusRestore(coveredBy: discard)
        .preference(key: SettingsDraftKey.self, value: !token.isEmpty)
        .preference(key: SettingsBusyKey.self, value: submitting || discard)
        .onChange(of: ChatSession(workspace)) { token = ""; dismiss() }
        .onChange(of: client.revision) {
            if !submitting, client.revision != review.revision { token = ""; dismiss() }
        }
        .accountEditorExit(blocked: submitting || discard, dirty: !token.isEmpty, requestClose: requestClose)
        .alert(L10n.text("Discard unsaved changes?"), isPresented: $discard) {
            Button(L10n.text("Keep editing"), role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button(L10n.text("Discard changes"), role: .destructive) { token = ""; dismiss() }
        } message: {
            Text(verbatim: L10n.text("Discard the new token for “\(accountTitle)”? The current connection will stay unchanged."))
        }
        .task(id: submitting) {
            guard submitting else { return }
            defer { submitting = false; token = "" }
            guard canSubmit else { failed = true; return }
            let input = token
            token = ""
            do {
                try await client.replaceHTTPToken(input, review: review)
                dismiss()
            } catch { failed = true }
        }
        .onDisappear { token = "" }
    }
}

extension ComponentAccountReview {
    static func httpTokenIssue(_ token: String) -> String? {
        guard !token.isEmpty, !validHTTPToken(token) else { return nil }
        if token.utf8.count > 8192 {
            return L10n.text("The token exceeds 8,192 bytes.")
        }
        return L10n.text("Remove leading or trailing spaces, line breaks and control characters.")
    }
}
