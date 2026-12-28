import AidesCore
import SwiftUI

extension HomeAgentSnapshot {
    var inboxUnreadCount: Int { items.count(where: { !$0.isRead }) }
}

/// Ordinary chats use the existing section and creation path. Home never
/// consumes their draft, even when the user switches away mid-composition.
struct HomeAgentSidebar: View {
    let page: WorkspacePage?
    let unread: Int
    let open: () -> Void
    let resume: (() -> Void)?

    var body: some View {
        let title = L10n.text("Inbox")
        let count = L10n.text("\(unread) unread")
        VStack(spacing: 4) {
            SidebarListRow(selected: page == .homeAgent, rowActions: nil,
                           labelHelp: unread > 0 ? "\(title) · \(count)" : title, action: open) {
                HStack(spacing: 3) {
                    ViewThatFits(in: .horizontal) {
                        Label(title, systemImage: "tray").fixedSize()
                        Text(title).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Text(verbatim: count)
                        .desktopUIFont(.caption, weight: .medium, monospacedDigit: true)
                        .fixedSize()
                        .opacity(unread > 0 ? 1 : 0)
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
