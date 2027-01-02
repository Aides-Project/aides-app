import SwiftUI

/// The owner revalidates this exact page and its installation when the button fires.
struct WorkspaceManageFeaturesButton: View {
    @Environment(\.isEnabled) private var enabled
    let page: AreaDestination
    let manage: (AreaDestination) -> Void

    var body: some View {
        if page.installation != nil {
            let title = L10n.text("Manage features for \(page.name)")
            Button(AreaFeatureShortcut.title) { manage(page) }
                .buttonStyle(.desktopFlat)
                .fixedSize(horizontal: false, vertical: true)
                .focusable(enabled)
                .onKeyPress(keys: [.return, .space], phases: .down) { key in
                    guard enabled, key.modifiers.isEmpty else { return .ignored }
                    manage(page)
                    return .handled
                }
                .help(title)
                .accessibilityLabel(title)
                .accessibilityIdentifier("component-page-manage-" + page.id)
        }
    }
}
