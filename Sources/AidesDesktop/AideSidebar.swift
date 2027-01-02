import SwiftUI

/// The pinned identity lives outside the scrollable ordinary chat section.
struct AideSidebar: View {
    let name: String
    let selected: Bool
    let open: () -> Void
    let resume: (() -> Void)?
    var draftSelected = false

    @Environment(\.desktopTypography) private var typography

    var body: some View {
        let size = max(18, typography.uiSize + 2)
        VStack(spacing: 4) {
            SidebarListRow(selected: selected, rowActions: nil, labelHelp: name, action: open, isPage: true) {
                HStack(spacing: 6) {
                    AidesMark()
                        .frame(width: size, height: size)
                        .accessibilityHidden(true)
                    Text(verbatim: name).truncationMode(.middle)
                }
            }
            .accessibilityIdentifier("home-aide")
            if let resume {
                SidebarListRow(selected: draftSelected, rowActions: nil,
                               labelHelp: L10n.text("Continue draft"), action: resume) {
                    Label(L10n.text("Continue draft"), systemImage: "pencil.line")
                }
                .accessibilityIdentifier("home-agent-resume-chat")
            }
        }
    }
}
