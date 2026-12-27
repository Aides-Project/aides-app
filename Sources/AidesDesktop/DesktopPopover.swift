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
                    .background {
                        PopoverBackdrop(origin: origin, presented: $presented)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    .onExitCommand { presented = false }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                        presented = false
                    }
            }
    }
}

extension ModalBackdrop {
    /// A click in an ancestor window may belong to the sheet hosting the
    /// transient. Leave unrelated windows and normal control transfers alone.
    static func targetsTransientOwner(_ event: NSEvent, owner: NSWindow) -> Bool {
        guard owner.attachedSheet == nil, let source = event.window else { return false }
        var window: NSWindow? = owner
        while let candidate = window, candidate !== source {
            window = candidate.sheetParent ?? candidate.parent
        }
        return window === source
    }

    static func consumeTransientClick(_ event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown, covers(event) else { return false }
        consume(event)
        return true
    }
}

/// AppKit may not dispatch an outside click to the popover when it lands
/// on an inactive sheet parent. Only monitor while this popover is mounted.
private struct PopoverBackdrop: NSViewRepresentable {
    let origin: WorkspacePresentation
    @Binding var presented: Bool

    final class Coordinator { var monitor: Any? }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak view] event in
            guard presented, let window = view?.window, window.isVisible, let owner = origin.window,
                  window.attachedSheet == nil,
                  !(window.childWindows ?? []).contains(where: { $0.isVisible && !$0.ignoresMouseEvents }),
                  ModalBackdrop.targetsTransientOwner(event, owner: owner),
                  ModalBackdrop.consumeTransientClick(event) else { return event }
            if (window.firstResponder as? NSTextView)?.hasMarkedText() != true { presented = false }
            return nil
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
        coordinator.monitor = nil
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
