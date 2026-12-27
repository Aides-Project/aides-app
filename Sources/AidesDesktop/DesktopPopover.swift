import AppKit
import SwiftUI

/// Leave the arrow and placement to AppKit. Even at the middle of the
/// shortest display there must be room for the arrow and the trigger.
struct DesktopPopoverSize: Equatable {
    let width: CGFloat
    let height: CGFloat

    init(screen: CGSize, preferred: CGFloat, font: CGFloat) {
        let extra = max(0, font - 13)
        width = max(1, min(preferred + 12 * extra, screen.width - 32))
        height = max(1, min(460 + 10 * extra, floor(screen.height / 2) - 42))
    }
}

extension View {
    /// A single scrolling surface for short menus and inspect-only details.
    /// Keep form state at the call site, so dismissal never commits a draft.
    func desktopPopover<Panel: View>(isPresented: Binding<Bool>, width: CGFloat = 340,
                                     @ViewBuilder content: @escaping () -> Panel) -> some View {
        modifier(DesktopPopover(presented: isPresented, width: width, panel: content))
    }
}

private struct DesktopPopover<Panel: View>: ViewModifier {
    @Binding var presented: Bool
    let width: CGFloat
    @ViewBuilder var panel: () -> Panel

    @Environment(\.desktopTypography) private var type
    @FocusState private var focused: Bool
    @ViewState private var restore = false
    @ViewState private var origin = WorkspacePresentation()

    func body(content: Content) -> some View {
        content
            .focused($focused)
            .background { WorkspaceWindowAnchor(owner: origin).allowsHitTesting(false).accessibilityHidden(true) }
            .onChange(of: presented) { _, showing in
                if showing {
                    restore = focused
                } else if restore {
                    restore = false
                    Task { @MainActor in
                        guard !presented, let window = origin.window, window.isKeyWindow,
                              window.attachedSheet == nil, !(window.firstResponder is NSTextView) else { return }
                        focused = true
                    }
                }
            }
            .popover(isPresented: $presented, attachmentAnchor: .rect(.bounds)) {
                let screen = (origin.window?.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 820, height: 522)
                DesktopPopoverScroll(size: .init(screen: screen, preferred: width, font: type.uiSize), panel: panel)
                    .onExitCommand { presented = false }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                        presented = false
                    }
            }
    }
}

struct DesktopPopoverScroll<Panel: View>: View {
    let size: DesktopPopoverSize
    @ViewBuilder var panel: () -> Panel
    @ViewState private var measured: CGFloat?

    var body: some View {
        ScrollView {
            // Popovers can start with the system style even when the window uses flat buttons.
            panel()
                .buttonStyle(.desktopFlat)
                .desktopUIFont(.body)
                .multilineTextAlignment(.leading)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { measured = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: size.width, height: min(measured ?? size.height, size.height))
        .privacySensitive()
    }
}
