import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct SidebarPageShortcutTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func mouseOpensOnlyOneDestination() async throws {
        _ = NSApplication.shared
        var events = [String]()
        let shortcut = SidebarPageShortcut(title: "Manage", show: { events.append("view") },
                                           manage: { events.append("manage") })
        let row = SidebarListRow(rowActions: nil, labelHelp: "Demo", action: shortcut.show, shortcut: shortcut) {
            Label("Demo", systemImage: "rectangle.split.1x2")
        }.frame(width: 180, height: 60)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 180, height: 60),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = SidebarTestHost(rootView: row)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        func click(_ count: Int) throws {
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: 60, y: 30),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: count, clickCount: count, pressure: 1))
                window.sendEvent(event)
            }
        }
        let delay = Duration.seconds(NSEvent.doubleClickInterval + 0.3)
        try click(1)
        try await Task.sleep(for: delay)
        #expect(events == ["view"])
        try click(1)
        try click(2)
        try await Task.sleep(for: delay)
        #expect(events == ["view", "manage"])
    }
}

private final class SidebarTestHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
