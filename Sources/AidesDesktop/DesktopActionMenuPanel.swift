import AppKit
import SwiftUI

@MainActor @Observable
final class DesktopActionMenuOwner {
    weak var anchor: DesktopActionMenuAnchor?
    var expanded = false
    var focused = false
}

final class DesktopActionMenuCommand: NSView {
    let id: UUID

    init(id: UUID) {
        self.id = id
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    weak var selection: DesktopActionMenuSelection?
    var action: (@MainActor () -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor @Observable
final class DesktopActionMenuSelection {
    let commands = NSHashTable<DesktopActionMenuCommand>.weakObjects()
    weak var panel: DesktopActionMenuPanel?
    private(set) var target: UUID?
    private(set) var keyboard = false
    private var pointerAtKey: CGPoint?

    var ordered: [DesktopActionMenuCommand] {
        commands.allObjects
            .filter { $0.window === panel && !$0.isHiddenOrHasHiddenAncestor }
            .map { ($0, $0.convert($0.bounds, to: nil).midY) }
            .sorted { $0.1 > $1.1 }.map(\.0)
    }

    func move(forward: Bool, edge: Bool = false) {
        let enabled = ordered.filter { $0.action != nil }
        guard !enabled.isEmpty else { return }
        let row: DesktopActionMenuCommand
        if !edge, let current = enabled.firstIndex(where: { $0.id == target }) {
            row = enabled[min(enabled.count - 1, max(0, current + (forward ? 1 : -1)))]
        } else {
            row = enabled[forward ? 0 : enabled.count - 1]
        }
        pointerAtKey = NSEvent.mouseLocation
        keyboard = true
        target = row.id
        row.scrollToVisible(row.bounds)
    }

    func hover(_ id: UUID, over: Bool) {
        // Scrolling a keyboard choice into view can generate tracking events
        // under an unmoved pointer. Never let that redirect Return.
        if keyboard && NSEvent.mouseLocation == pointerAtKey { return }
        guard over || target == id || keyboard else { return }
        keyboard = false
        target = over ? id : nil
    }

    private func command(_ id: UUID) -> DesktopActionMenuCommand? {
        commands.allObjects.first { $0.id == id && $0.window === panel && !$0.isHiddenOrHasHiddenAncestor }
    }

    func choose(_ id: UUID) {
        guard let panel, let anchor = panel.anchor, anchor.popup === panel,
              let action = command(id)?.action else { return }
        // Give a following sheet/save panel the original key window, and
        // revoke all callbacks from this presentation before running one.
        anchor.dismiss()
        action()
    }

    func confirm() {
        guard let target, let row = command(target),
              !row.bounds.intersection(row.visibleRect).isEmpty else { return }
        choose(target)
    }
}

/// A child panel escapes clipped stacks and never becomes the key window.
/// Keep the same hosting controller across refreshes, so SwiftUI can retire
/// the command associated with a removed ForEach ID instead of reusing its index.
final class DesktopActionMenuPanel: NSPanel {
    weak var anchor: DesktopActionMenuAnchor?
    let selection = DesktopActionMenuSelection()
    private let host = NSHostingController(rootView: AnyView(EmptyView()))
    private let scroll = NSScrollView()
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(anchor: DesktopActionMenuAnchor) {
        self.anchor = anchor
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        selection.panel = self
        isOpaque = false
        hasShadow = true
        backgroundColor = .clear
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        isMovable = false
        worksWhenModal = true
        isExcludedFromWindowsMenu = true
        let surface = NSView()
        surface.wantsLayer = true
        surface.layer?.cornerCurve = .continuous
        surface.layer?.cornerRadius = 12
        surface.setAccessibilityElement(true)
        surface.setAccessibilityRole(.menu)
        contentView = surface
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        surface.addSubview(scroll)
        scroll.documentView = host.view
    }

    func update(style: DesktopPickerStyle, content: AnyView) {
        guard let anchor, let parent = anchor.window, let surface = contentView else { return }
        let rect = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }
            ?? parent.screen
        host.rootView = content
        let ideal = host.view.intrinsicContentSize
        let width = max(rect.width, 184, min(ceil(ideal.width) + 10, style.font.pointSize * 26))
        func placement(_ height: CGFloat) -> CGRect {
            DesktopPickerStyle.panelFrame(anchor: rect, window: parent.convertToScreen(parent.contentLayoutRect),
                                           screen: screen?.visibleFrame ?? parent.frame,
                                           desired: CGSize(width: width, height: height), rtl: style.rtl)
        }
        let maximum = placement(style.triggerHeight * 9)
        func measure(_ width: CGFloat) -> CGFloat {
            ceil(host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        }
        var height = measure(maximum.width - 10)
        setFrame(placement(min(height + 10, maximum.height)), display: false)
        surface.layer?.backgroundColor = NSColor(style.palette.surface.color).cgColor
        surface.layer?.borderWidth = style.palette.increased ? 1 : 0.5
        surface.layer?.borderColor = NSColor(style.palette.edge.color).cgColor
        scroll.frame = surface.bounds.insetBy(dx: 5, dy: 5)
        scroll.hasVerticalScroller = height > scroll.frame.height
        if scroll.contentSize.width < scroll.frame.width { height = measure(scroll.contentSize.width) }
        host.view.frame = CGRect(x: 0, y: 0, width: scroll.contentSize.width, height: height)
        host.view.layoutSubtreeIfNeeded()
        invalidateShadow()
    }
}

final class DesktopActionMenuAnchor: NSView {
    weak var owner: DesktopActionMenuOwner?
    private(set) var popup: DesktopActionMenuPanel?
    private var render: ((DesktopActionMenuSelection) -> AnyView)?
    private var focusedKey: (@MainActor (NSEvent) -> Bool)?
    private var style: DesktopPickerStyle?
    private var monitor: Any?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var acceptsFirstResponder: Bool { render != nil }
    override var canBecomeKeyView: Bool { acceptsFirstResponder && !isHiddenOrHasHiddenAncestor }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        owner?.focused = true
        observe()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        detach()
        return true
    }

    func configure(enabled: Bool, style: DesktopPickerStyle,
                   focusedKey: (@MainActor (NSEvent) -> Bool)? = nil,
                   render: @escaping (DesktopActionMenuSelection) -> AnyView) {
        self.style = style
        self.render = enabled ? render : nil
        self.focusedKey = enabled ? focusedKey : nil
        if !enabled {
            dismiss()
        } else if let popup {
            popup.update(style: style, content: render(popup.selection))
        }
        observe()
    }

    func open(fromKeyboard keyboard: Bool, forward: Bool = true) {
        guard popup == nil, let style, let render, let window, !isHiddenOrHasHiddenAncestor else { return }
        guard window.makeFirstResponder(self), window.firstResponder === self, self.window === window else { return }
        let panel = DesktopActionMenuPanel(anchor: self)
        popup = panel
        panel.update(style: style, content: render(panel.selection))
        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        owner?.expanded = true
        observe()
        NSAccessibility.post(element: panel.contentView ?? panel, notification: .init(rawValue: "AXMenuOpened"))
        if keyboard { panel.selection.move(forward: forward, edge: true) }
    }

    func dismiss() {
        guard let panel = popup else { return }
        popup = nil
        panel.anchor = nil
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        owner?.expanded = false
        NSAccessibility.post(element: panel.contentView ?? panel, notification: .init(rawValue: "AXMenuClosed"))
        observe()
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
        owner?.focused = false
        dismiss()
        stopObserving()
    }

    private func stopObserving() {
        NotificationCenter.default.removeObserver(self)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func observe() {
        guard owner?.focused == true, render != nil, let window else {
            if monitor != nil { stopObserving() }
            return
        }
        guard monitor == nil else { return }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification,
                     NSWindow.didResizeNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged), name: name, object: window)
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel
        ]) { [weak self] event in
            guard let self, let window = self.window else { return event }
            if event.type == .keyDown {
                return event.window === window && self.handle(event) ? nil : event
            }
            if let panel = self.popup, event.window !== panel,
               ModalBackdrop.targetsTransientOwner(event, owner: window) {
                let sameButton = event.window === window && event.type == .leftMouseDown
                    && self.bounds.intersection(self.visibleRect).contains(self.convert(event.locationInWindow, from: nil))
                if !sameButton {
                    let covered = ModalBackdrop.consumeTransientClick(event)
                    self.dismiss()
                    if covered { return nil }
                }
            }
            return event
        }
    }

    @objc private func windowChanged(_ notification: Notification) { dismiss() }

    private func handle(_ event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return false }
        if popup == nil, window?.attachedSheet == nil, focusedKey?(event) == true { return true }
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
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
        case 36, 76, 49:
            if event.isARepeat { return true }
            if let popup { popup.selection.confirm() } else { open(fromKeyboard: true) }
        case 125, 126, 115, 119:
            let forward = event.keyCode == 125 || event.keyCode == 115
            if let popup {
                popup.selection.move(forward: forward, edge: event.keyCode == 115 || event.keyCode == 119)
            } else {
                open(fromKeyboard: true, forward: forward)
            }
        default:
            return false
        }
        return true
    }
}
