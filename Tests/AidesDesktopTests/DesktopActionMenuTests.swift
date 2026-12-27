#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Synthetic events stay in two non-activating, invisible windows owned by
/// this process. No file dialogs, services, or real accounts are involved.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_ACTION_MENU"] == "1"))
@MainActor
struct DesktopActionMenuTests {
    @MainActor @Observable fileprivate final class Model {
        var options = Array(0..<40)
        var disabled: Int?
        var enabled = true
        var toggled = false
        var writes: [Int] = []
    }

    private struct Fixture: View {
        @Bindable var model: Model
        let chinese: Bool
        var body: some View {
            VStack {
                DesktopActionMenu(chinese ? "导出" : "Export") {
                    Button(chinese ? "离线" : "Offline") { model.writes.append(-1) }.disabled(true)
                    Toggle(chinese ? "包含预览" : "Include previews", isOn: $model.toggled)
                    Section(chinese ? "设备" : "Devices") {
                        ForEach(model.options, id: \.self) { id in
                            // Identical titles deliberately cannot be used as identity.
                            Button(chinese ? "同名设备" : "Same name") { model.writes.append(id) }
                                .disabled(model.disabled == id)
                                .accessibilityIdentifier("device-\(id)")
                        }
                    }
                    Divider()
                    Button(chinese ? "移除…" : "Remove…", role: .destructive) { model.writes.append(-2) }
                }
                .disabled(!model.enabled)
                .accessibilityIdentifier("export-menu")

                DesktopActionMenu(iconOnly: true) {
                    Button(chinese ? "查看" : "View") { model.writes.append(-3) }
                } label: {
                    Label(chinese ? "更多" : "More", systemImage: "ellipsis.circle")
                }
            }
            .frame(width: chinese ? 270 : 560, height: 490)
            .fontWeight(.bold)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderedProminent)
        }
    }

    private final class Window: NSPanel {
        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            child.alphaValue = 0
            child.ignoresMouseEvents = true
            super.addChildWindow(child, ordered: place)
        }

        func key(_ code: UInt16, repeatKey: Bool = false, shift: Bool = false) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: shift ? .shift : [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                isARepeat: repeatKey, keyCode: code))
            NSApp.sendEvent(event)
        }

        func click(_ view: NSView) throws {
            let rect = view.convert(view.bounds, to: nil)
            let window = try #require(view.window)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: rect.midX, y: rect.midY),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                NSApp.sendEvent(event)
            }
        }

        func settle() async throws {
            contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            contentView?.layoutSubtreeIfNeeded()
        }
    }

    private func run(theme: DesktopTheme = .study, chinese: Bool = false,
                     body: (Window, Model, DesktopActionMenuAnchor, DesktopActionMenuAnchor) async throws -> Void) async throws {
        _ = NSApplication.shared
        let model = Model()
        let host = NSHostingView(rootView: Fixture(model: model, chinese: chinese)
            .environment(\.desktopAccent, DesktopAccent(theme: theme))
            .environment(\.desktopTypography, DesktopTypography(ui: chinese ? 20 : 13))
            .environment(\.colorScheme, chinese ? .dark : .light))
        let window = Window(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        window.center()
        window.orderBack(nil)
        defer { window.makeFirstResponder(nil); window.close() }
        try await window.settle()
        @MainActor func anchors(_ parent: NSView) -> [DesktopActionMenuAnchor] {
            if let anchor = parent as? DesktopActionMenuAnchor { return [anchor] }
            return parent.subviews.flatMap { anchors($0) }
        }
        let views = anchors(host).sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
        try #require(views.count == 2)
        try await body(window, model, views[0], views[1])
    }

    @Test(arguments: DesktopTheme.allCases, [false, true])
    func pointerKeyboardFocusAndLongMenus(theme: DesktopTheme, chinese: Bool) async throws {
        try await run(theme: theme, chinese: chinese) { window, model, anchor, second in
            try window.click(anchor)
            try await window.settle()
            let popup = try #require(anchor.popup)
            #expect(popup.contentView?.accessibilityRole() == .menu)
            #expect(popup.frame.width < window.frame.width)
            #expect(!popup.canBecomeKey && window.firstResponder === anchor)
            let rows = popup.selection.ordered
            try #require(rows.count == 43)
            #expect(rows[0].action == nil && rows[1].action != nil)
            #expect(rows[1].bounds.height >= (chinese ? 45 : 35))
            popup.selection.hover(rows[1].id, over: true)
            popup.selection.hover(rows[2].id, over: true)
            popup.selection.hover(rows[1].id, over: false)
            #expect(popup.selection.target == rows[2].id)
            try window.click(rows[2])
            try await window.settle()
            #expect(model.writes == [0] && anchor.popup == nil)
            popup.selection.choose(rows[3].id)
            try window.key(36, repeatKey: true)
            #expect(model.writes == [0] && anchor.popup == nil)
            try window.key(49)
            try window.key(36)
            #expect(model.toggled && anchor.popup == nil)
            try window.key(125)
            try window.key(119)
            let long = try #require(anchor.popup)
            let last = try #require(long.selection.ordered.last)
            #expect(long.selection.target == last.id && last.visibleRect.intersects(last.bounds))
            try window.key(53)
            #expect(anchor.popup == nil && window.firstResponder === anchor && model.writes == [0])
            try window.key(126)
            try window.key(48)
            #expect(anchor.popup == nil && window.firstResponder === second)
            try window.key(48, shift: true)
            #expect(window.firstResponder === anchor)
            try window.key(36)
            try window.click(second)
            try await window.settle()
            #expect(anchor.popup == nil && second.popup != nil && model.writes == [0])
        }
    }

    @Test func accessibleTriggerAndRowsKeepTheirNamesAndCommands() async throws {
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        try await run(chinese: true) { window, model, anchor, _ in
            @MainActor func control(in host: NSWindow, id: String) async throws -> AnyObject? {
                let root = try #require(host.contentView)
                for _ in 0..<5 {
                    _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                    _ = root.accessibilityHitTest(host.convertPoint(toScreen: .init(x: 20, y: 20)))
                    try await window.settle()
                    var pending: [AnyObject] = [root]
                    var seen = Set<ObjectIdentifier>()
                    while let item = pending.popLast(), seen.count < 500 {
                        guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                        if item.accessibilityIdentifier?() == id { return item }
                        pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                    }
                }
                return nil
            }
            let first = try await control(in: window, id: "export-menu")
            let trigger = try #require(first)
            #expect(trigger.accessibilityLabel?() == "导出")
            try #require(trigger.accessibilityPerformPress?() == true)
            try await window.settle()
            let popup = try #require(anchor.popup)
            let result = try await control(in: popup, id: "device-0")
            let button = try #require(result)
            #expect(button.accessibilityLabel?() == "同名设备")
            try #require(button.accessibilityPerformPress?() == true)
            try await window.settle()
            #expect(model.writes == [0] && anchor.popup == nil)
            _ = button.accessibilityPerformPress?()
            try await window.settle()
            #expect(model.writes == [0])
        }
    }

    @Test func refreshedListNeverConfirmsAReplacementOrDisabledTarget() async throws {
        try await run { window, model, anchor, _ in
            try #require(window.makeFirstResponder(anchor))
            try window.key(125)
            try window.key(125)
            let selectedID = anchor.popup?.selection.target
            let initial = try #require(selectedID)
            model.options.removeFirst()
            try await window.settle()
            #expect(anchor.popup?.selection.ordered.contains(where: { $0.id == initial }) != true)
            try window.key(36)
            #expect(model.writes.isEmpty)
            anchor.dismiss()
            try window.key(36)
            try window.key(125)
            model.disabled = 1
            try await window.settle()
            try window.key(36)
            #expect(model.writes.isEmpty)
            try window.key(125)
            try window.key(125)
            try window.key(36)
            #expect(model.writes == [2])
            try window.key(36)
            model.enabled = false
            try await window.settle()
            #expect(anchor.popup == nil && !anchor.acceptsFirstResponder)
            try window.click(anchor)
            #expect(anchor.popup == nil && model.writes == [2])
        }
    }
}
#endif
