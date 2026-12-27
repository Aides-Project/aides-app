import AppKit
import SwiftUI

extension View {
    /// Attach inside the sheet so dismiss belongs to this presentation.
    /// A custom action should use the same departure gate as Done.
    func modalBackdropDismiss(disabled: Bool = false, perform: (@MainActor () -> Void)? = nil) -> some View {
        background {
            ModalBackdropAnchor(level: nil, disabled: disabled, action: perform)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    /// Replace only the gesture registration when the owning session changes.
    /// The editor and its draft remain mounted, but a press that started on
    /// the previous lease cannot dismiss the replacement on mouse-up.
    func modalBackdropDismiss(lease: WorkspaceRouteLease, disabled: Bool = false,
                              perform: (@MainActor () -> Void)? = nil) -> some View {
        background {
            ModalBackdropAnchor(level: nil, disabled: disabled, action: perform)
                .id(lease)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    /// Attach to the entire card (including padding), not to the dimming color.
    func modalBackdropCard(level: Int, disabled: Bool = false, perform: @escaping @MainActor () -> Void) -> some View {
        background {
            ModalBackdropAnchor(level: level, disabled: disabled, action: perform)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private struct ModalBackdropAnchor: NSViewRepresentable {
    let level: Int?
    let disabled: Bool
    let action: (@MainActor () -> Void)?
    @Environment(\.dismiss) private var dismiss

    final class Anchor: NSView {
        var registration: ModalBackdrop.Registration?
        var level: Int?
        var disabled = false
        var action: @MainActor () -> Void = {}

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach()
        }

        func attach() {
            registration?.invalidate()
            registration = nil
            guard let window else { return }
            registration = ModalBackdrop.register(window: window, anchor: self, level: level,
                                                  disabled: disabled, action: action)
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        let changed = view.level != level
        view.level = level
        view.disabled = disabled
        view.action = action ?? { [dismiss] in dismiss() }
        if changed { view.attach() }
        view.registration?.update(disabled: disabled, action: view.action)
    }

    static func dismantleNSView(_ view: Anchor, coordinator: Coordinator) {
        view.registration?.invalidate()
        view.registration = nil
        view.action = {}
    }
}

/// One application-local monitor observes the down/up pair *before* AppKit
/// blocks dispatch to a sheet's parent. Never send a key or click to another
/// window. A sheet without an explicit opt-in always shields its ancestors.
@MainActor
enum ModalBackdrop {
    @MainActor
    final class Registration {
        fileprivate weak var window: NSWindow?
        fileprivate weak var anchor: NSView?
        fileprivate let level: Int?
        fileprivate var disabled: Bool
        fileprivate var action: @MainActor () -> Void

        fileprivate init(window: NSWindow, anchor: NSView?, level: Int?, disabled: Bool,
                         action: @escaping @MainActor () -> Void) {
            self.window = window
            self.anchor = anchor
            self.level = level
            self.disabled = disabled
            self.action = action
        }

        func update(disabled: Bool, action: @escaping @MainActor () -> Void) {
            if disabled != self.disabled { ModalBackdrop.cancel(self) }
            self.disabled = disabled
            self.action = action
        }

        func invalidate() {
            ModalBackdrop.cancel(self)
            window = nil
            action = {}
            ModalBackdrop.remove(self)
        }

        fileprivate var visible: Bool {
            guard let window, window.isVisible else { return false }
            if let anchor { return anchor.window === window && !anchor.isHiddenOrHasHiddenAncestor }
            return level == nil
        }
    }

    private struct WeakEntry { weak var value: Registration? }

    @MainActor private struct Hit {
        let top: NSWindow
        let registration: Registration?
        var transient: Bool {
            (top.childWindows ?? []).contains { $0.isVisible && !$0.ignoresMouseEvents }
                || (NSApp.modalWindow != nil && NSApp.modalWindow !== top)
                || (top.firstResponder as? NSTextView)?.hasMarkedText() == true
        }
    }

    @MainActor private final class Press: NSObject {
        weak var source: NSWindow?
        weak var registration: Registration?
        let origin: CGPoint
        var cancelled: Bool

        init(source: NSWindow, registration: Registration?, origin: CGPoint, cancelled: Bool) {
            self.source = source
            self.registration = registration
            self.origin = origin
            self.cancelled = cancelled
            super.init()
            guard !cancelled, let top = registration?.window else { return }
            // A temporary system decision can disappear before mouse-up,
            // leaving precisely the same token and coordinates underneath.
            for name in [NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
                         NSWindow.willCloseNotification, NSWindow.didResignKeyNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(cancel), name: name, object: top)
            }
        }

        @objc private func cancel(_ notification: Notification) { cancelled = true }

        deinit { NotificationCenter.default.removeObserver(self) }
    }

    private static var entries = [WeakEntry]()
    private static var monitor: Any?
    private static var press: Press?
    private static weak var consumed: NSEvent?
    private static weak var lastRoot: NSWindow?
    private static var lastTime: TimeInterval = 0

    static func register(sheet: NSWindow, action: @escaping @MainActor () -> Void) -> Registration {
        register(window: sheet, anchor: nil, level: nil, disabled: false, action: action)
    }

    fileprivate static func register(window: NSWindow, anchor: NSView?, level: Int?, disabled: Bool,
                                     action: @escaping @MainActor () -> Void) -> Registration {
        let token = Registration(window: window, anchor: anchor, level: level, disabled: disabled, action: action)
        entries.removeAll { $0.value?.window == nil }
        entries.append(WeakEntry(value: token))
        if let source = press?.source, root(source) === root(window) { press?.cancelled = true }
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [
                .leftMouseDown, .leftMouseDragged, .leftMouseUp, .scrollWheel, .rightMouseDown, .otherMouseDown
            ]) { event in filter(event) }
        }
        return token
    }

    private static func cancel(_ token: Registration) {
        if press?.registration === token { press?.cancelled = true }
    }

    private static func remove(_ token: Registration) {
        entries.removeAll { $0.value === token || $0.value?.window == nil }
        guard entries.isEmpty else { return }
        // Keep the monitor through the trailing click even if the last layer
        // has gone away. The originating window may already be interactive.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
            guard entries.isEmpty, let current = monitor,
                  ProcessInfo.processInfo.systemUptime - lastTime >= NSEvent.doubleClickInterval else { return }
            NSEvent.removeMonitor(current)
            monitor = nil
            press = nil
        }
    }

    /// A temporary menu may run its own monitor before or after ours.
    static func consume(_ event: NSEvent) {
        consumed = event
        guard event.type == .leftMouseDown else { return }
        press?.cancelled = true
        guard let source = event.window, covers(event) else { return }
        // The transient can consume down *after* our monitor passed it on
        // or *before* we receive it at all. Keep its release and any trailing
        // double-click out of the newly uncovered window in both cases.
        press = Press(source: source, registration: nil, origin: event.locationInWindow, cancelled: true)
        lastRoot = root(source)
        lastTime = ProcessInfo.processInfo.systemUptime
    }

    static func covers(_ event: NSEvent) -> Bool { hit(event) != nil }

    private static func root(_ window: NSWindow) -> NSWindow {
        var root = window
        while let parent = root.sheetParent { root = parent }
        return root
    }

    private static func hit(_ event: NSEvent) -> Hit? {
        guard let source = event.window else { return nil }
        let point = source.convertPoint(toScreen: event.locationInWindow)
        var top = root(source)
        var inContent = false
        var found = false
        while true {
            if top === source { found = true }
            if top.contentLayoutRect.contains(top.convertPoint(fromScreen: point)) { inContent = true }
            guard let sheet = top.attachedSheet else { break }
            top = sheet
        }
        guard found, inContent else { return nil }
        // Prefer the most recently mounted of equal levels. A higher drawer
        // owns even the part of the dimming area outside its parent sheet.
        let layers = entries.reversed().compactMap(\.value).filter { $0.window === top }
        if let card = layers.filter({ $0.level != nil }).max(by: { ($0.level ?? 0) < ($1.level ?? 0) }) {
            guard let view = card.anchor, card.visible, !view.bounds.isEmpty else {
                return Hit(top: top, registration: nil)
            }
            let local = view.convert(top.convertPoint(fromScreen: point), from: nil)
            guard !view.bounds.contains(local) else { return nil }
            return Hit(top: top, registration: card)
        }
        guard top.sheetParent != nil, !top.frame.contains(point) else { return nil }
        return Hit(top: top, registration: layers.first)
    }

    private static func filter(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .leftMouseDown:
            press = nil
            guard let source = event.window else { return event }
            if event.clickCount > 1, root(source) === lastRoot,
               ProcessInfo.processInfo.systemUptime - lastTime <= NSEvent.doubleClickInterval {
                press = Press(source: source, registration: nil, origin: event.locationInWindow, cancelled: true)
                return nil
            }
            guard let hit = hit(event), let token = hit.registration, !hit.transient else { return event }
            press = Press(source: source, registration: token, origin: event.locationInWindow,
                          cancelled: consumed === event || event.clickCount != 1
                            || event.modifierFlags.contains(.control) || token.disabled || !token.visible)
            return nil
        case .leftMouseDragged:
            guard press != nil else { return event }
            press?.cancelled = true
            return nil
        case .leftMouseUp:
            guard let down = press else { return event }
            press = nil
            guard !down.cancelled, let source = down.source, source === event.window,
                  let token = down.registration, token.visible, !token.disabled,
                  event.clickCount == 1, !event.modifierFlags.contains(.control),
                  abs(event.locationInWindow.x - down.origin.x) <= 4,
                  abs(event.locationInWindow.y - down.origin.y) <= 4,
                  let hit = hit(event), hit.registration === token, !hit.transient else { return nil }
            lastRoot = root(source)
            lastTime = ProcessInfo.processInfo.systemUptime
            token.action()
            return nil
        default:
            press?.cancelled = true
            return event
        }
    }
}
