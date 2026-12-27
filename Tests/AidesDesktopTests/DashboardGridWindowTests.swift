#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct DashboardGridWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_GALLERY"] == "1"))
    func noInstallationsStillOpenTheGalleryAndReturnToOneDashboardAction() async throws {
        let app = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            app.finishLaunching()
        }
        let workspace = Workspace(preview: true)
        try #require(workspace.isPreview)
        workspace.deviceID = UUID()
        let area = Area(name: "Dashboard Test", icon: .book, sortOrder: 0)
        workspace.state.areas = [area]
        let snapshot = ComponentJSON.object([
            "workspaceID": .string(UUID().uuidString), "revision": .number(2), "widgetRevision": .number(0),
            "memberships": .bool(true), "areaEnabled": .bool(true), "componentsAlwaysOn": .number(1),
            "widgetGrid": .object(["version": .number(2), "areaRevision": .number(0), "items": .array([])]),
            "bindings": .array([]), "installations": .array([])
        ])
        var requests = [String]()
        let client = ComponentClient(area: area.id) { request in
            requests.append(request["action"]?.stringValue ?? "")
            guard request["action"] == .string("catalog"), request["area"] == .string(area.id.uuidString)
            else { throw ServerError.invalidResponse }
            return snapshot
        }
        await client.refresh()
        let session = try #require(AreaSession(preview: workspace, client: client))
        let dashboard = AreaDashboard(workspace: workspace, area: area, session: session,
            selection: .dashboard, show: { _ in Issue.record("Left dashboard") },
            openChat: { _ in Issue.record("Opened chat") }, openSettings: { Issue.record("Bypassed gallery") })
            .environment(\.appearsActive, true)
            .desktopColors()
            .background(Color(nsColor: .windowBackgroundColor))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 952, height: 640),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: dashboard)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
            session.invalidate()
        }

        try await wait { buttons("edit-dashboard", in: window).count == 1 && client.widgetLayout.grid?.columns == 4 }
        let action = try #require(buttons("edit-dashboard", in: window).first)
        let label = action.accessibilityLabel?() ?? action.accessibilityTitle?() ?? ""
        #expect(label.contains("Edit widgets") || label.contains("编辑小组件"))
        try capture(window, name: "empty-dashboard")
        try #require(action.accessibilityPerformPress?() == true)
        try await wait {
            guard let sheet = window.attachedSheet else { return false }
            return buttons("widget-gallery-center", in: sheet).count == 1
        }
        let sheet = try #require(window.attachedSheet)
        try await Task.sleep(for: .milliseconds(220))
        try capture(sheet, name: "empty-widget-gallery")
        let done = try #require(buttons("widget-gallery-done", in: sheet).first)
        try #require(done.accessibilityPerformPress?() == true)
        try await wait { window.attachedSheet == nil && buttons("edit-dashboard", in: window).count == 1 }
        window.setContentSize(NSSize(width: 380, height: 470))
        try await wait { client.widgetLayout.grid?.columns == 2 }
        try capture(window, name: "empty-dashboard-narrow")
        window.setContentSize(NSSize(width: 952, height: 640))
        try await wait { client.widgetLayout.grid?.columns == 4 }
        #expect(requests == ["catalog"])
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<65 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(80))
        }
        try #require(condition())
    }

    private func buttons(_ id: String, in window: NSWindow) -> [AnyObject] {
        guard let view = window.contentView else { return [] }
        view.layoutSubtreeIfNeeded()
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 24, y: 24)))
        var nodes = [view as AnyObject]
        var seen = Set<ObjectIdentifier>()
        var matches = [AnyObject]()
        while let item = nodes.popLast(), seen.count < 800 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            if item.accessibilityIdentifier?() == id, item.accessibilityRole?() == .button,
               item.isAccessibilityEnabled?() != false, item.accessibilityFrame?().isEmpty == false {
                matches.append(item)
            }
            nodes += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return matches
    }

    private func capture(_ window: NSWindow, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_DASHBOARD_EVIDENCE"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let bytes = try #require(image.representation(using: .png, properties: [:]))
        try bytes.write(to: directory.appending(path: name + ".png"))
    }
}
#endif
