import SwiftUI

enum WorkspacePageMetrics {
    static let headerHeight: CGFloat = 50
    static let horizontalInset: CGFloat = 20
    static let footerInset: CGFloat = 12
}

extension EnvironmentValues {
    /// A workspace-wide connection warning belongs below the title, including
    /// on routes whose content or permissions are still loading.
    @Entry var workspacePageNotice: AnyView? = nil
}

/// Fixed page chrome shared by ordinary pages and the scrolling chat overlay.
/// Pass the destination's full, already localized name. Actions keep their own
/// shortcuts, help, accessibility identities and ownership of presented sheets.
struct WorkspacePageHeader<Actions: View>: View {
    @Environment(\.workspacePageNotice) private var notice
    private let title: String
    private let id: String
    private let actions: Actions

    init(_ title: String, id: String = "workspace-page-header", @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.id = id
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(verbatim: title)
                    .desktopUIFont(.title3)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("workspace-page-title")
                    .allowsHitTesting(false)
                Spacer(minLength: 4)
                actions.layoutPriority(1)
            }
            .padding(.horizontal, WorkspacePageMetrics.horizontalInset)
            .frame(height: WorkspacePageMetrics.headerHeight)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(id)
            notice
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A parent that owns source selection can supply this outside a child panel.
/// The controls, including any wrapping, determine the entire reserved height.
struct WorkspacePageFooter<Controls: View>: View {
    private let controls: Controls

    init(@ViewBuilder _ controls: () -> Controls) {
        self.controls = controls()
    }

    var body: some View {
        controls
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, WorkspacePageMetrics.horizontalInset)
            .padding(.vertical, WorkspacePageMetrics.footerInset)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Use at the root of a workspace detail page. Content supplies its own scroll
/// view, grid or pane so that navigation never changes the scroll owner.
struct WorkspacePageLayout<Actions: View, Content: View, Footer: View>: View {
    private let header: WorkspacePageHeader<Actions>
    private let content: Content
    private let footer: Footer

    init(_ title: String, id: String = "workspace-page-header",
         @ViewBuilder actions: () -> Actions,
         @ViewBuilder content: () -> Content,
         @ViewBuilder footer: () -> Footer = { EmptyView() }) {
        header = WorkspacePageHeader(title, id: id, actions: actions)
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if Footer.self != EmptyView.self {
                WorkspacePageFooter { footer }
            }
        }
    }
}
