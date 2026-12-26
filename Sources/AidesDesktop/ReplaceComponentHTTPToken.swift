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

    private var canSubmit: Bool {
        workspace.componentAccountChannel != nil && workspace.currentWorkspaceID == review.workspace &&
            client.revision == review.revision && client.connections.contains(review.account) &&
            review.allowsReplacement && review.legacyHTTP && ComponentAccountReview.validHTTPToken(token)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: review.account.fieldName + " · " + String(review.account.fieldID.prefix(8)))
                        Text(verbatim: review.account.accountDetail)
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
                        } else {
                            DesktopEditableField(L10n.text("Access token"), text: $token, secure: true)
                                .accessibilityIdentifier("replace-http-token")
                        }
                    }
                }
            }.formStyle(.desktopSettings).disabled(submitting)
            SettingsActions(alignment: .trailing) {
                Button(failed ? L10n.text("Done") : L10n.text("Cancel")) {
                    if token.isEmpty { dismiss() } else { discard = true }
                }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Replace credential"), role: .destructive) { submitting = true }
                    .disabled(!canSubmit || failed)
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
        .interactiveDismissDisabled(!token.isEmpty || submitting)
        .alert(L10n.text("Discard unsaved changes?"), isPresented: $discard) {
            Button(L10n.text("Keep editing"), role: .cancel) {}
            Button(L10n.text("Discard changes"), role: .destructive) { token = ""; dismiss() }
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
