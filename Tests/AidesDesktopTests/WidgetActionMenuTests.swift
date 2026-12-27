#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Route events through a real menu anchor in an isolated, invisible window.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_ACTION_MENU"] == "1"))
@MainActor
struct WidgetActionMenuTests {
    private final class Panel: NSPanel {
        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            child.alphaValue = 0
            child.ignoresMouseEvents = true
            super.addChildWindow(child, ordered: place)
        }

        func send(_ code: UInt16, flags: NSEvent.ModifierFlags = []) throws {
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber, context: nil,
                characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code))
            NSApp.sendEvent(key)
        }
    }

    @Test func focusedTriggerRoutesOneMoveAndDoesNotStealTyping() async throws {
        _ = NSApplication.shared
        let id = UUID().uuidString, workspace = UUID()
        let row = ComponentJSON.object([
            "id": .string(id), "version": .number(1), "generation": .string(UUID().uuidString),
            "name": .string(""), "size": .string("small"), "hidden": .bool(false), "placeholder": .bool(false)
        ])
        var calls = 0
        let client = ComponentClient(area: UUID()) { _ in
            calls += 1
            return .object([
                "revision": .number(1), "workspaceID": .string(workspace.uuidString), "installations": .array([]),
                "widgetRevision": .number(1), "widgetGrid": .object([
                    "version": .number(2), "areaRevision": .number(1), "columns": .number(2), "items": .array([row])
                ])
            ])
        }
        await client.refresh()
        let layout = client.widgetLayout
        let item = try #require(layout.grid?[id])
        var reveals = [WidgetGridPosition]()
        var configured = 0
        let host = NSHostingView(rootView: Color.clear.frame(width: 184, height: 184)
            .widgetLayoutActions(layout: layout, item: item, title: "Agenda") { configured += 1 }
            .environment(\.widgetReveal) { point, _ in reveals.append(point) })
        let panel = Panel(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                          styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.contentView = host
        panel.orderBack(nil)
        defer {
            client.invalidate()
            panel.makeFirstResponder(nil)
            panel.close()
        }
        try await Task.sleep(for: .milliseconds(80))
        @MainActor func find(_ view: NSView) -> DesktopActionMenuAnchor? {
            if let anchor = view as? DesktopActionMenuAnchor { return anchor }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }
        let anchor = try #require(find(host))
        try #require(anchor.canBecomeKeyView && panel.makeFirstResponder(anchor))
        try panel.send(36)
        try await Task.sleep(for: .milliseconds(80))
        let menu = try #require(anchor.popup)
        #expect(menu.selection.ordered.count == 10)
        try panel.send(53)
        #expect(anchor.popup == nil && panel.firstResponder === anchor && configured == 0)
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 30))
        host.addSubview(text)
        try #require(panel.makeFirstResponder(text))
        try panel.send(124, flags: [.option, .command])
        #expect(reveals.isEmpty && !layout.busy)
        try #require(panel.makeFirstResponder(anchor))
        try panel.send(124, flags: [.option, .command, .numericPad, .function])
        #expect(reveals == [.init(row: 0, column: 1)] && layout.busy)
        #expect(layout.grid?[id]?.position == reveals.first)
        #expect(calls == 1)
    }
}
#endif
