import AppKit

class DesktopPickerButton: NSView {
    var hovered = false { didSet { needsDisplay = true } }
    var pressed = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) { pressed = isAccessibilityEnabled() }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        if pressed && contains(event) { _ = accessibilityPerformPress() }
    }

    func contains(_ event: NSEvent) -> Bool {
        event.window === window && bounds.intersection(visibleRect).contains(convert(event.locationInWindow, from: nil))
    }
}

/// The focus owner stays in the presenting window. A non-activating child
/// panel can escape every ancestor ScrollView without stealing Tab or
/// intercepting the first click on another control.
final class DesktopPickerTrigger: DesktopPickerButton {
    private var items: [DesktopPickerItem] = []
    private var current: DesktopPickerItem?
    private var style: DesktopPickerStyle?
    private var choose: ((AnyHashable) -> Void)?
    private var popup: DesktopPickerPanel?
    private var monitor: Any?
    private var prefix = ""
    private var typedAt: TimeInterval = 0

    func configure(title: String, placeholder: String, items: [DesktopPickerItem],
                   selection: AnyHashable, enabled: Bool, style: DesktopPickerStyle,
                   choose: @escaping (AnyHashable) -> Void) {
        self.choose = choose
        let selected = items.first { $0.id == selection }
        var display = selected ?? DesktopPickerItem(DesktopOption(selection, placeholder,
                                                                 disabled: style.componentSettings))
        // When an authorized subtitle is the only visible difference, keep it
        // on the closed button as well. Never fall back to displaying a raw ID.
        if style.componentSettings, !style.compactSource, let selected, let detail = selected.detail, !detail.isEmpty,
           items.contains(where: { $0.id != selected.id && $0.title == selected.title }) {
            display = DesktopPickerItem(DesktopOption(selection, selected.title + " (" + detail + ")",
                systemImage: selected.systemImage, swatch: selected.swatch, disabled: selected.disabled))
        }
        let enabled = enabled && items.contains { !$0.disabled }
        let changed = accessibilityLabel() != title || self.items != items || self.style != style || self.current != display
        self.style = style
        self.items = items
        current = display
        let detail = style.componentSettings ? display.detail : nil
        toolTip = [display.title, detail].compactMap { $0 }.joined(separator: "\n")
        setAccessibilityElement(true)
        setAccessibilityRole(.popUpButton)
        setAccessibilityLabel(title)
        setAccessibilityValue(display.title)
        setAccessibilityHelp(detail)
        setAccessibilityEnabled(enabled)
        setAccessibilityExpanded(popup != nil)
        invalidateIntrinsicContentSize()
        needsDisplay = true
        if !enabled {
            dismiss()
        } else if changed, let popup {
            let previous = popup.highlightedID
            // Never redirect a pending confirmation to a replacement device,
            // account or resource when the source list refreshes.
            if let previous, !items.contains(where: { $0.id == previous && !$0.disabled }) {
                dismiss()
                return
            }
            populate(popup, leading: previous ?? selected?.id, keyboard: popup.keyboard)
        }
    }

    override var intrinsicContentSize: NSSize {
        fittingSize(forWidth: nil)
    }

    func fittingSize(forWidth proposed: CGFloat?) -> NSSize {
        guard let style, let current else { return .zero }
        let limit = style.font.pointSize * (style.componentSettings ? 32 : 24)
        let width = min(style.idealWidth(current, trigger: true), limit, proposed ?? limit)
        return NSSize(width: width, height: style.height(current, width: width, trigger: true))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let style, let current else { return }
        style.draw(current, in: bounds, trigger: true, selected: popup != nil,
                   enabled: isAccessibilityEnabled(), hovered: hovered, pressed: pressed,
                   focused: window?.firstResponder === self && window?.isKeyWindow == true)
    }

    override var acceptsFirstResponder: Bool { isAccessibilityEnabled() }
    override var canBecomeKeyView: Bool { acceptsFirstResponder && !isHiddenOrHasHiddenAncestor }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        needsDisplay = true
        if monitor == nil {
            // A default button's Return and a sheet's Escape key equivalent
            // would otherwise execute before the focused view gets keyDown.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [
                .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel
            ]) { [weak self] event in
                guard let self, let window = self.window, window.firstResponder === self else { return event }
                if event.type == .keyDown {
                    return event.window === window && self.handle(event) ? nil : event
                }
                if let popup = self.popup, event.window !== popup,
                   ModalBackdrop.targetsTransientOwner(event, owner: window),
                   event.type != .leftMouseDown || !self.contains(event) {
                    let covered = ModalBackdrop.consumeTransientClick(event)
                    self.dismiss()
                    if covered { return nil }
                }
                return event
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(windowChanged),
                                               name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(windowChanged),
                                               name: NSWindow.willBeginSheetNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(windowChanged),
                                               name: NSWindow.didResizeNotification, object: window)
        return true
    }

    @objc private func windowChanged(_ notification: Notification) { dismiss() }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        detach()
        return true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { detach() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidHide() {
        dismiss()
        super.viewDidHide()
    }

    func detach() {
        dismiss()
        NotificationCenter.default.removeObserver(self)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    override func accessibilityPerformPress() -> Bool {
        if popup != nil {
            dismiss()
            return true
        }
        return open(keyboard: false)
    }

    override func accessibilityPerformShowMenu() -> Bool { popup != nil || open(keyboard: true) }

    override func keyDown(with event: NSEvent) {
        if !handle(event) { super.keyDown(with: event) }
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              isAccessibilityEnabled() else { return false }
        switch event.keyCode {
        case 48:
            dismiss()
            if event.modifierFlags.contains(.shift) {
                window?.selectPreviousKeyView(self)
            } else {
                window?.selectNextKeyView(self)
            }
        case 53:
            guard popup != nil else { return false }
            dismiss()
        case 36, 76, 49: // Return, keypad Enter, Space
            if event.isARepeat { return true }
            if let popup {
                if let id = popup.confirmationID { confirm(id) }
            } else {
                return open(keyboard: true)
            }
        case 125, 126, 115, 119: // Down, Up, Home, End
            let opening = popup == nil
            guard !opening || open(keyboard: true) else { return false }
            let edge = event.keyCode == 115 || event.keyCode == 119
            if edge || !opening {
                let forward = event.keyCode == 125 || event.keyCode == 115
                popup?.move(forward: forward, edge: edge)
            }
        default:
            guard let text = event.characters, text.count == 1,
                  text.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { return false }
            guard popup != nil || open(keyboard: true) else { return false }
            prefix = (event.timestamp - typedAt < 0.7 ? prefix : "") + text
            typedAt = event.timestamp
            popup?.find(prefix: prefix)
        }
        return true
    }

    private func open(keyboard: Bool) -> Bool {
        guard isAccessibilityEnabled(), let window, !isHiddenOrHasHiddenAncestor,
              window.makeFirstResponder(self), window.firstResponder === self else { return false }
        let panel = DesktopPickerPanel()
        popup = panel
        populate(panel, leading: current?.id, keyboard: keyboard)
        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        setAccessibilityExpanded(true)
        setAccessibilityLinkedUIElements([panel])
        NSAccessibility.post(element: self, notification: .valueChanged)
        needsDisplay = true
        return true
    }

    private func populate(_ panel: DesktopPickerPanel, leading: AnyHashable?, keyboard: Bool) {
        guard let window, let style else { return }
        let anchor = window.convertToScreen(convert(bounds, to: nil))
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: anchor.midX, y: anchor.midY)) }
            ?? window.screen
        panel.populate(items: items, selection: current?.id, leading: leading, keyboard: keyboard, style: style,
                       title: accessibilityLabel() ?? "", anchor: anchor,
                       window: window.convertToScreen(window.contentLayoutRect),
                       screen: screen?.visibleFrame ?? window.frame) { [weak self, weak panel] id in
            guard let self, let panel, self.popup === panel else { return }
            self.confirm(id)
        }
    }

    private func confirm(_ id: AnyHashable) {
        guard popup != nil, items.contains(where: { $0.id == id && !$0.disabled }) else { return }
        dismiss()
        choose?(id)
    }

    private func dismiss() {
        prefix = ""
        needsDisplay = true
        guard let panel = popup else { return }
        popup = nil
        setAccessibilityLinkedUIElements(nil)
        setAccessibilityExpanded(false)
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }
}
