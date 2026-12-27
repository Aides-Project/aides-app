import SwiftUI

struct WorkspaceChoiceView: View {
    let item: SavedWorkspace
    let target: String
    let decide: (WorkspaceChoice?) -> Void
    @ViewState private var deleting = false
    @ViewState private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("Switch workspace"))
                .desktopUIFont(.title3, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SettingsDetail(L10n.text("Server address"), value: target)
                    VStack(alignment: .leading, spacing: 4) {
                        SettingsDetail(L10n.text("Local workspace"), value: item.name)
                        Text(verbatim: item.identity.path)
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).textSelection(.enabled)
                    }
                    Picker(L10n.text("Local workspace"), selection: $deleting) {
                        Text(L10n.text("Keep on this Mac")).tag(false)
                        Text(L10n.text("Permanently delete")).tag(true)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    .accessibilityIdentifier("server-workspace-choice")
                    Text(L10n.text("Chats, projects, documents, memories, components, credentials and schedules stay separate. Saved workspaces stop running. External files and shared models are kept. Unsaved drafts will close."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            Divider()
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel")) { decide(nil) }.keyboardShortcut(.cancelAction)
                if deleting {
                    Button(L10n.text("Review deletion…"), role: .destructive) { confirming = true }
                        .accessibilityIdentifier("server-review-delete")
                } else {
                    Button(L10n.text("Keep and switch")) { decide(.keep) }
                        .buttonStyle(.desktopFlatProminent)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("server-keep-switch")
                }
            }
        }
        .padding(18)
        .modalBackdropDismiss(disabled: confirming) { decide(nil) }
        // Confirm in the active sheet. Dismissing it and opening an alert
        // on its parent in the same turn can lose the second decision.
        .alert(L10n.text("Permanently delete the local workspace?"), isPresented: $confirming) {
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button(L10n.text("Permanently delete"), role: .destructive) {
                if deleting { decide(.delete(item.identity)) }
            }
        } message: {
            Text(verbatim: item.deletionSummary + "\n\n" + L10n.text("Server address") + "\n" + target)
        }
    }
}

extension SavedWorkspace {
    var deletionSummary: String {
        name + "\n" + id.uuidString + "\n" + identity.path + "\n\n" +
            L10n.text("This permanently deletes chats, projects, documents, memories, components, credentials and schedules. External files and shared models are kept.")
    }
}
