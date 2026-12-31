import AidesCore
import SwiftUI

/// A draft from a previous version may outlive its selection or connection.
/// Removing the restriction is explicit and never submits the message.
struct NameDraftWarning: View {
    let workspace: Workspace
    let draft: UUID
    let model: ModelProfile?

    private var nextSend: String {
        guard let model, ChatSession(workspace) != nil else {
            return L10n.text("Check the model and context before sending.")
        }
        if model.kind.isLocal {
            return L10n.text("After unlinking, sending uses the workspace host’s local model and its usual context.")
        }
        let destination = workspace.state.billingLabel(for: model)
        return L10n.text("After unlinking, sending shares the message and its usual context with \(destination) in the cloud.")
    }

    static var reason: String {
        L10n.text("Saved names are no longer used for new replies. Your draft hasn’t been sent.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Self.reason).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("name-draft-reselect")
            Text(verbatim: nextSend)
                .fixedSize(horizontal: false, vertical: true)
            Button(L10n.text("Unlink saved name from draft")) {
                workspace.clearSources(in: draft)
            }
            .disabled(workspace.isWorking)
            .accessibilityIdentifier("name-draft-remove")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .desktopUIFont(.callout)
    }
}
