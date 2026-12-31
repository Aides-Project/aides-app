import AidesCore
import SwiftUI

/// Short-lived review of the specific local database that rejected a pairing.
/// Never persisted in the switch journal or supplied by a network peer.
struct LocalPairingRecovery: Equatable, Identifiable {
    let id = UUID()
    let identity: WorkspaceIdentity
    var retained: SavedWorkspace?
}

struct LocalPairingRecoveryButton: View {
    let workspace: Workspace
    @ViewState private var review: LocalPairingRecovery?

    var body: some View {
        if let request = workspace.localRecovery {
            Button(L10n.text("Recover access…")) { review = request }
                .disabled(workspace.isConnectionBusy || workspace.isWorking || workspace.hasPendingTransition)
                .accessibilityIdentifier("recover-local-pairing")
                .alert(L10n.text("Pair this Mac as a new device?"), isPresented: Binding(
                    get: { review != nil }, set: { if !$0 { review = nil } }
                ), presenting: review) { target in
                    Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
                    Button(L10n.text("Authorize this Mac")) {
                        Task { await workspace.recoverLocalPairing(target) }
                    }
                    .disabled(target != request)
                } message: { target in
                    Text(verbatim: L10n.text("Only the owner of this local workspace should continue. This grants full workspace access with a new device identity. Shared folders and pending actions from the old device identity won’t transfer.")
                        + (target.retained == nil ? "" : "\n" + L10n.text("This will switch from the current server to the saved workspace."))
                        + "\n\n" + (target.retained?.name ?? workspace.localWorkspace?.name ?? L10n.text("Local workspace"))
                        + "\n" + target.identity.path + "\n" + target.identity.id.uuidString)
                }
        }
    }
}
