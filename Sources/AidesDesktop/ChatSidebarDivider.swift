import AppKit
import SwiftUI

struct ChatSidebarSize {
    static let defaultScale: CGFloat = 1.25
    let minimum: CGFloat
    var maximum: CGFloat { minimum * 2.1 }

    init(windowWidth: CGFloat) {
        minimum = min(244, max(188, windowWidth * 0.24))
    }

    func clampedWidth(_ width: CGFloat) -> CGFloat {
        min(maximum, max(minimum, width))
    }

    func snapsClosed(at proposedWidth: CGFloat) -> Bool {
        // A small overdrag keeps resizing at the minimum from accidentally closing the list.
        proposedWidth < minimum - 14
    }
}

struct ChatSidebarDivider: View {
    @Environment(\.appearsActive) private var active
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.desktopPalette) private var palette
    let width: CGFloat
    let size: ChatSidebarSize
    let resize: (CGFloat) -> Void
    let collapse: () -> Void

    var body: some View {
        Grip(divider: self, enabled: isEnabled && active, palette: palette)
            .frame(width: 12)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.text("Chat list width"))
            .accessibilityValue("\(Int(width.rounded()))")
            .accessibilityAdjustableAction { adjustment in
                switch adjustment {
                case .increment: resize(size.clampedWidth(width + 16))
                case .decrement:
                    if width <= size.minimum { collapse() }
                    else { resize(size.clampedWidth(width - 16)) }
                @unknown default: break
                }
            }
            .accessibilityIdentifier("chat-list-divider")
    }

    private struct Grip: NSViewRepresentable {
        let divider: ChatSidebarDivider
        let enabled: Bool
        let palette: DesktopPalette

        func makeNSView(context: Context) -> ChatSidebarResizeView { ChatSidebarResizeView() }
        func updateNSView(_ view: ChatSidebarResizeView, context: Context) {
            view.configure(divider, enabled: enabled, palette: palette, direction: context.environment.layoutDirection)
        }
    }
}

/// The view that owns the mouse sequence also owns the cursor. A background
/// cursor rect alone stops applying as soon as the drag outruns the divider.
final class ChatSidebarResizeView: NSView {
    private struct Press {
        let origin: NSPoint
        let width: CGFloat
        let direction: LayoutDirection
        var moved = false

        // AppKit gives physical window coordinates, even when SwiftUI
        // places the sidebar on the right. Keep one sign throughout the drag.
        func proposed(at point: NSPoint) -> CGFloat {
            let delta = point.x - origin.x
            return width + (direction == .rightToLeft ? -delta : delta)
        }
    }

    private static let resizeCursor = NSCursor.columnResize
    private var divider: ChatSidebarDivider?
    private var direction: LayoutDirection = .leftToRight
    private var palette: DesktopPalette?
    private var tracking: NSTrackingArea?
    private var press: Press?
    private var escape: Any?
    private var highlighted = false

    fileprivate func configure(_ divider: ChatSidebarDivider, enabled: Bool, palette: DesktopPalette,
                               direction: LayoutDirection) {
        self.divider = enabled ? divider : nil
        self.direction = direction
        if self.palette != palette {
            self.palette = palette
            needsDisplay = true
        }
        if !enabled { finish() }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let palette else { return }
        let thickness: CGFloat = highlighted ? 2 : 1
        NSColor(highlighted ? palette.focus : palette.edge.color).setFill()
        NSRect(x: bounds.midX - thickness / 2, y: bounds.minY, width: thickness, height: bounds.height).fill()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        trackBounds()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackBounds()
    }

    // SwiftUI hosts can leave NSView unclipped. visibleRect may span the whole
    // window, so bind both hover and release checks to the actual 12 pt grip.
    private func trackBounds() {
        guard tracking?.rect != bounds else { return }
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [
            .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow
        ], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private func updateCursor(inside: Bool) {
        let show = (inside || press != nil) && divider != nil && window?.isKeyWindow == true
        if show {
            Self.resizeCursor.set()
        } else if highlighted, NSCursor.current === Self.resizeCursor {
            NSCursor.arrow.set()
        }
        if highlighted != show {
            highlighted = show
            needsDisplay = true
        }
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor(inside: true) }
    override func mouseEntered(with event: NSEvent) { updateCursor(inside: true) }
    override func mouseExited(with event: NSEvent) { updateCursor(inside: false) }

    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let divider, let window, window.isKeyWindow else { return }
        if press != nil { finish() }
        press = Press(origin: event.locationInWindow, width: divider.width, direction: direction)
        updateCursor(inside: true)
        escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window, event.window === window, event.keyCode == 53 else { return event }
            self.cancelOperation(nil)
            return (window.firstResponder as? NSTextView)?.hasMarkedText() == true ? event : nil
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let divider, var press else { return }
        updateCursor(inside: true)
        let point = event.locationInWindow
        guard press.moved || hypot(point.x - press.origin.x, point.y - press.origin.y) >= 2 else { return }
        press.moved = true
        self.press = press
        divider.resize(divider.size.clampedWidth(press.proposed(at: point)))
    }

    override func mouseUp(with event: NSEvent) {
        guard let divider, let press else { return }
        finish(inside: bounds.intersection(visibleRect).contains(convert(event.locationInWindow, from: nil)))
        guard press.moved else { return }
        let proposed = press.proposed(at: event.locationInWindow)
        if divider.size.snapsClosed(at: proposed) {
            divider.collapse()
        } else {
            divider.resize(divider.size.clampedWidth(proposed))
        }
    }

    private func finish(inside: Bool = false) {
        if let escape { NSEvent.removeMonitor(escape) }
        escape = nil
        press = nil
        updateCursor(inside: inside)
    }

    override func cancelOperation(_ sender: Any?) {
        let start = press
        finish()
        if let start, start.moved { divider?.resize(start.width) }
    }

    @objc private func deactivate(_ notification: Notification) { cancelOperation(nil) }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow {
            finish()
            let center = NotificationCenter.default
            for name in [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification,
                         NSWindow.willCloseNotification] {
                if let window { center.removeObserver(self, name: name, object: window) }
                if let newWindow {
                    center.addObserver(self, selector: #selector(deactivate), name: name, object: newWindow)
                }
            }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidHide() {
        finish()
        super.viewDidHide()
    }
}
