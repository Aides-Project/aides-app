import SwiftUI

/// Ordinary chats use the existing section and creation path. Home never
/// consumes their draft, even when the user switches away mid-composition.
struct HomeAgentSidebar: View {
    let page: WorkspacePage?
    let unread: Int
    let open: () -> Void
    let resume: (() -> Void)?

    var body: some View {
        VStack(spacing: 4) {
            SidebarListRow(selected: page == .homeAgent, rowActions: nil,
                           labelHelp: L10n.text("Inbox"), action: open) {
                HStack(spacing: 3) {
                    ViewThatFits(in: .horizontal) {
                        Label(L10n.text("Inbox"), systemImage: "tray").fixedSize()
                        Text(L10n.text("Inbox")).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Text(unread, format: .number)
                        .desktopUIFont(.caption, weight: .semibold, monospacedDigit: true)
                        .fixedSize()
                        .frame(minWidth: 20, alignment: .trailing)
                        .opacity(unread > 0 ? 1 : 0)
                        .accessibilityLabel(L10n.text("\(unread) unread"))
                        .accessibilityHidden(unread == 0)
                }
            }
            .accessibilityIdentifier("home-agent-overview")
            if let resume {
                SidebarListRow(selected: page == .compose(.home), rowActions: nil,
                               labelHelp: L10n.text("Continue draft"), action: resume) {
                    Label(L10n.text("Continue draft"), systemImage: "pencil.line")
                }
                .accessibilityIdentifier("home-agent-resume-chat")
            }
        }
    }
}
