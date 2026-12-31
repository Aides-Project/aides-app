import AppKit
import SwiftUI

/// Shared geometry for large management surfaces. Use the presented size, not
/// the preferred size, so split panes adapt when the parent window shrinks.
struct ManagementLayout: Equatable {
    let width: CGFloat
    let height: CGFloat
    let sidebar: CGFloat
    let drawerWidth: CGFloat
    let inset: CGFloat

    var compact: Bool { sidebar == 0 }
    var paneWidth: CGFloat { max(1, width - sidebar) }
    var bodyWidth: CGFloat { max(1, paneWidth - inset * 2) }

    init(size: CGSize, font: CGFloat) {
        width = max(0, size.width)
        height = max(0, size.height)
        let extra = max(0, font - 13)
        sidebar = width <= 570 + extra * 14 ? 0 : min(226, max(176, (width * 0.195).rounded() + extra * 3))
        drawerWidth = max(1, min(208 + extra * 5, width - 36))
        inset = width < 705 ? 16 : width < 980 ? 22 : 38
    }

    static func preferred(screen: CGSize, parent: CGSize) -> CGSize {
        CGSize(width: max(1, min(1160, screen.width - 32, parent.width - 24)),
               height: max(1, min(780, screen.height - 54, parent.height - 24)))
    }

    @MainActor static func preferred(_ parent: NSWindow?) -> CGSize {
        let screen = (parent?.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1200, height: 840)
        return preferred(screen: screen, parent: parent?.contentLayoutRect.size ?? screen)
    }
}

typealias CenterLayout = ManagementLayout

extension View {
    /// Sheet hosts should supply their parent when known. Capture the value
    /// once per presentation, never resize from the sheet's own key window.
    @MainActor func managementSheetSize(_ preferred: CGSize? = nil) -> some View {
        modifier(ManagementSheetSizing(preferred: preferred))
    }
}

private struct ManagementSheetSizing: ViewModifier {
    @Environment(\.desktopPalette) private var palette
    @ViewState private var size: CGSize

    init(preferred: CGSize?) {
        _size = ViewState(initialValue: preferred ?? ManagementLayout.preferred(NSApp?.keyWindow?.sheetParent ?? NSApp?.keyWindow))
    }

    func body(content: Content) -> some View {
        content
            // Sheets start a new presentation. Restore the window's neutral
            // default here, including action bars outside the scrolling form.
            .buttonStyle(.desktopFlat)
            .frame(minWidth: min(300, size.width), idealWidth: size.width, maxWidth: .infinity,
                   minHeight: min(260, size.height), idealHeight: size.height, maxHeight: .infinity)
            .presentationSizing(.fitted)
            .presentationBackground(palette.surface.color)
    }
}

/// Keeps the content subtree mounted at the same structural location across
/// sidebar transitions. Each caller owns navigation, drafts and any approvals.
struct ManagementShell<Sidebar: View, Toolbar: View, Content: View>: View {
    @Binding var drawer: Bool
    let onEscape: () -> Void
    var onFind: (() -> Void)? = nil
    @ViewBuilder let sidebar: (CGFloat) -> Sidebar
    @ViewBuilder let toolbar: (ManagementLayout) -> Toolbar
    @ViewBuilder let content: (ManagementLayout) -> Content

    @Environment(\.desktopTypography) private var type
    @Environment(\.desktopPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        GeometryReader { geometry in
            let layout = ManagementLayout(size: geometry.size, font: type.uiSize)
            let presented = drawer && layout.compact
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    if !layout.compact { panel(width: layout.sidebar) }
                    VStack(alignment: .leading, spacing: 0) {
                        toolbar(layout)
                        content(layout)
                    }
                    .frame(width: layout.paneWidth, height: layout.height, alignment: .topLeading)
                }
                .managementFocusRestore(coveredBy: presented)
                .allowsHitTesting(!presented)
                .disabled(presented)
                .accessibilityHidden(presented)
                if presented {
                    Color.black.opacity(opaque ? 0.65 : 0.20)
                        .accessibilityHidden(true)
                    panel(width: layout.drawerWidth)
                        .modalBackdropCard(level: 1) { drawer = false }
                        .accessibilityAddTraits(.isModal)
                }
            }
            .background(palette.surface.color)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .onChange(of: layout.compact, initial: true) { _, compact in
                if !compact && drawer { drawer = false }
            }
            .background {
                if let onFind {
                    Button("") {
                        if layout.compact { drawer = true }
                        onFind()
                    }
                    .keyboardShortcut("f")
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
                }
            }
            .onExitCommand {
                guard (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
                if drawer { drawer = false }
                else { onEscape() }
            }
        }
    }

    private func panel(width: CGFloat) -> some View {
        sidebar(width)
            .frame(width: width)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .background(palette.sidebar.color)
            .overlay(alignment: .trailing) { Divider().overlay(palette.edge.color) }
    }
}

/// A Form or List already owns scrolling and goes directly in ManagementShell.
/// For ordinary content use this view with the offset saved by the caller's history.
struct ManagementScroll<Destination: Equatable, Content: View>: View {
    let layout: ManagementLayout
    let destination: Destination
    var offset: Binding<CGFloat> = .constant(0)
    @ViewBuilder let content: () -> Content

    @ViewState private var position = ScrollPosition(edge: .top)

    var body: some View {
        ScrollView {
            content()
                .frame(width: layout.bodyWidth, alignment: .topLeading)
                .padding(.top, 4).padding(.bottom, 24)
                .frame(maxWidth: .infinity)
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self) { max(0, $0.contentOffset.y) } action: { _, y in
            if y != offset.wrappedValue { offset.wrappedValue = y }
        }
        .onChange(of: destination) { position.scrollTo(y: offset.wrappedValue) }
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// The back chevron leaves the management surface. History navigation stays
/// in the content toolbar and each caller keeps its own search editor.
struct ManagementSidebarHeader<Search: View>: View {
    let title: String
    let identifier: String
    let back: () -> Void
    @ViewBuilder let search: () -> Search

    @Environment(\.desktopPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button(action: back) {
                    Image(systemName: "chevron.backward").desktopUIFont(.title3, weight: .medium)
                }
                .buttonStyle(DesktopIconButtonStyle())
                .focusable(true, interactions: .activate)
                .onKeyPress(.return) { back(); return .handled }
                .help(L10n.text("Back to app"))
                .accessibilityLabel(L10n.text("Back to app"))
                .accessibilityIdentifier(identifier + "-back-to-app")
                Text(verbatim: title)
                    .desktopUIFont(.body, weight: .semibold)
                    .foregroundStyle(palette.text.color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier(identifier + "-sidebar-title")
            }
            .frame(minHeight: 58)
            search()
                .padding(.bottom, 5)
        }
        .padding(.horizontal, 9)
    }
}

struct ManagementToolbar: View {
    let compact: Bool
    let title: String
    let showSidebar: () -> Void
    let done: () -> Void
    let back: () -> Void
    let forward: () -> Void
    let canBack: Bool
    let canForward: Bool
    let identifier: String
    var information: (label: String, action: () -> Void)? = nil
    var contextTitle: String? = nil

    // A width change can cause a separate SwiftUI update outside the
    // presenting task. Keep its observable localization, not a language snapshot.
    private let localization = DesktopLocalization.shared
    @Environment(\.desktopTypography) private var typography
    @ViewState private var availableWidth: CGFloat = 0

    private var visibleContext: String? {
        guard compact, let contextTitle, !contextTitle.isEmpty else { return nil }
        return contextTitle
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title)
                .font(.system(size: typography.uiSize + (information == nil ? 0 : compact ? 1 : 3), weight: .semibold))
                .lineLimit(2)
                .help(title)
            // When the sidebar becomes a drawer, keep the scope in view
            // without pushing the page title or history controls offscreen.
            if let visibleContext {
                Text(verbatim: visibleContext)
                    .desktopUIFont(.caption, weight: .regular)
                    .foregroundStyle(DesktopSecondary())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(visibleContext)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    var body: some View {
        let wrap = availableWidth > 0 && availableWidth < 180 + typography.uiSize * 10
        VStack(spacing: 4) {
            controls(wrap: wrap)
            if wrap { heading.padding(.horizontal, 7) }
        }
        .padding(.vertical, wrap || visibleContext != nil ? 6 : 0)
        .padding(.horizontal, compact || availableWidth < 529 ? 9 : availableWidth < 780 ? 15 : 30)
        .frame(minHeight: 58)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
    }

    private func controls(wrap: Bool) -> some View {
        let language = localization.language
        return HStack(spacing: 0) {
            if compact {
                tool("sidebar.left", L10n.lookup("Show sidebar", language: language), action: showSidebar)
            }
            tool("arrow.left", L10n.lookup(identifier == "settings" ? "Back in Settings" : "Back", language: language),
                 action: back)
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!canBack)
            tool("arrow.right", L10n.lookup(identifier == "settings" ? "Forward in Settings" : "Forward", language: language),
                 action: forward)
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!canForward)
            if wrap { Spacer(minLength: 0) }
            else { heading.padding(.leading, compact ? 3 : 8) }
            if let information {
                tool("info.circle", information.label, action: information.action)
            }
            Button(L10n.lookup("Done", language: language), action: done)
                .desktopUIFont(.body, weight: .semibold)
                .buttonStyle(.desktopFlat)
                .focusable(true, interactions: .activate)
                .onKeyPress(.return) { done(); return .handled }
                .fixedSize()
                .padding(.leading, compact ? 2 : 9)
                .accessibilityIdentifier(identifier + "-done")
        }
    }

    private func tool(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        // Keep the existing action and accessibility identifiers across layouts.
        let icon = switch symbol {
        case "arrow.left": "arrow.backward"
        case "arrow.right": "arrow.forward"
        case "sidebar.left": "sidebar.leading"
        default: symbol
        }
        return Button(action: action) {
            if information == nil && symbol.hasPrefix("arrow.") {
                Image(systemName: icon)
                    .font(.system(size: min(14, max(12, typography.uiSize - 2)), weight: .regular))
            } else {
                Image(systemName: icon).desktopUIFont(.title3, weight: .light)
            }
        }
        .buttonStyle(DesktopIconButtonStyle())
        .focusable(true, interactions: .activate)
        .onKeyPress(.return) { action(); return .handled }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(toolIdentifier(symbol))
    }

    func toolIdentifier(_ symbol: String) -> String {
        if identifier == "settings" {
            if symbol == "arrow.left" { return "settings-history-back" }
            if symbol == "arrow.right" { return "settings-history-forward" }
        }
        return identifier + "-" + symbol
    }
}
