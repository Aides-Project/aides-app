#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// The real Dashboard, its widget action menu, the rename sheet and the
/// gallery are driven through their public controls. Only transport is local.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
struct WidgetRenameBackdropTests {
    private typealias JSON = ComponentJSON

    @MainActor private final class Host {
        let workspace = Workspace(preview: true)
        let area = Area(name: "Studio", icon: .book, sortOrder: 0)
        let workspaceID = UUID().uuidString, installation = UUID().uuidString
        let generation = UUID().uuidString, first = UUID().uuidString, second = UUID().uuidString
        var writes = [JSON]()
        var committed = false
        var saving = false

        init() {
            workspace.state.areas = [area]
            workspace.deviceID = UUID()
        }

        private func card(_ id: String) -> JSON {
            .object(["id": .string(id), "generation": .string(generation), "hidden": .bool(false),
                     "row": .number(0), "column": .number(id == first ? 0 : 1),
                     "version": .number(1), "name": .string(id == first ? "Agenda" : "Desk"),
                     "size": .string("small"), "placeholder": .bool(false)])
        }

        private var catalog: JSON {
            let cards = committed ? writes[0].items("items").map { $0.updating("placeholder", .bool(false)) }
                                  : [card(first), card(second)]
            let bindings = cards.map { item in
                JSON.object(["id": .string(item.fieldID), "area": .string(area.id.uuidString),
                             "installation": .string(installation), "kind": .string("widget"),
                             "name": .string("Agenda"), "entry": .string("agenda"), "version": .number(1),
                             "configuredEnabled": .bool(true), "enabled": .bool(true),
                             "projects": .array([]), "widgetLayout": item])
            }
            let package = JSON.object([
                "id": .string(installation), "generation": .string(generation), "source": .string("github"),
                "official": .bool(true), "memberAreas": .array([.string(area.id.uuidString)]),
                "widgetTemplates": .object(["agenda": .object(["legacyKind": .string("events")])]),
                "manifest": .object(["id": .string("calendar"), "name": .string("Calendar"), "version": .string("1.0.0"),
                                     "widgets": .array([.object(["id": .string("agenda"), "name": .string("Agenda")])])])
            ])
            let revision = JSON.number(committed ? 1 : 0)
            return .object([
                "workspaceID": .string(workspaceID), "revision": .number(1), "memberships": .bool(true),
                "componentsAlwaysOn": .number(1), "areaEnabled": .bool(true), "activationVersion": .number(1),
                "featureSwitchVersion": .number(1), "activity": .bool(true), "bindings": .array(bindings),
                "installations": .array([package]), "widgetRevision": revision,
                "widgetGrid": .object(["version": .number(2), "areaRevision": revision, "items": .array(cards),
                                       "columns": committed ? writes[0]["columns"] ?? .null : .number(4)])
            ])
        }

        func client() -> ComponentClient {
            ComponentClient(area: area.id) { [self] fields in
                let request = JSON.object(fields)
                switch request.text("action") {
                case "page": throw URLError(.notConnectedToInternet)
                case "catalog": return catalog
                case "activity": return .object(["items": .array([])])
                default:
                    writes.append(request)
                    try #require(writes.count == 1 && request.text("action") == "widgetLayout")
                    try #require(request.text("area") == area.id.uuidString && request.text("workspaceID") == workspaceID)
                    while saving { try await Task.sleep(for: .milliseconds(30)) }
                    committed = true
                    return request.updating("areaRevision", .number(1)).updating("widgetRevision", .number(1))
                }
            }
        }
    }

    private final class DashboardWindow: NSWindow {
        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            child.alphaValue = 0
            super.addChildWindow(child, ordered: place)
        }
    }

    private func dashboard(_ run: (Host, ComponentClient, NSWindow) async throws -> Void) async throws {
        let app = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            app.finishLaunching()
        }
        let host = Host()
        let client = host.client()
        await client.refresh()
        let session = try #require(AreaSession(preview: host.workspace, client: client))
        let view = AreaDashboard(workspace: host.workspace, area: host.area, session: session, selection: .dashboard,
                                 show: { _ in Issue.record("Unexpected navigation") },
                                 openChat: { _ in Issue.record("Unexpected conversation") },
                                 openSettings: { Issue.record("Unexpected settings") })
            .environment(\.appearsActive, true).desktopColors().background(Color(nsColor: .windowBackgroundColor))
        let window = DashboardWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 920),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: view)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        defer {
            host.saving = false
            if let sheet = window.attachedSheet {
                if let child = sheet.attachedSheet { sheet.endSheet(child) }
                window.endSheet(sheet)
            }
            window.close()
            session.invalidate()
        }
        try await settle()
        try await run(host, client, window)
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(480)) }

    private func wait(_ step: String, until ready: () -> Bool) async throws {
        for _ in 0..<60 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(80))
        }
        try #require(ready(), "\(step)")
    }

    private func button(_ name: String, in window: NSWindow) -> AnyObject? {
        guard let view = window.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = view.accessibilityHitTest(window.convertPoint(toScreen: NSPoint(x: 20, y: 20)))
        var queue: [AnyObject] = [view]
        var seen = Set<ObjectIdentifier>()
        while let node = queue.popLast(), seen.count < 1200 {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            if node.accessibilityRole?() == .button && node.isAccessibilityEnabled?() != false,
               node.accessibilityIdentifier?() == name || node.accessibilityLabel?() == name { return node }
            queue += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return nil
    }

    private func press(_ name: String, in window: NSWindow) async throws {
        try await wait(name) { button(name, in: window) != nil }
        let action = try #require(button(name, in: window))
        try #require(action.accessibilityPerformPress?() == true)
        try await settle()
    }

    private func click(_ window: NSWindow, at point: NSPoint, count: Int = 1) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: count, pressure: 1))
            NSApp.sendEvent(event)
        }
    }

    private func capture(_ window: NSWindow, _ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_WIDGET_RENAME_EVIDENCE"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let view = try #require(window.contentView)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: directory.appending(path: name + ".png"))
    }

    private func openRename(_ host: Host, in root: NSWindow) async throws -> NSWindow {
        try await press("widget-actions-" + host.first, in: root)
        let menu = try #require(root.childWindows?.first(where: { $0.isVisible }))
        try await press(ccText("Rename widget…", "重命名小组件…"), in: menu)
        let rename = try #require(root.attachedSheet)
        try await wait("Name field") { rename.firstResponder is NSTextView }
        return rename
    }

    private func searchField(_ root: NSView) -> NSTextField? {
        if let field = root as? NSTextField, field.isEditable { return field }
        for child in root.subviews {
            if let field = searchField(child) { return field }
        }
        return nil
    }

    private func choose(_ label: String, in alert: NSWindow) async throws {
        var views = [try #require(alert.contentView)]
        while let view = views.popLast() {
            if let button = view as? NSButton, button.title == label {
                button.performClick(nil)
                try await settle()
                return
            }
            views += view.subviews
        }
        Issue.record("Missing alert button \(label)")
    }

    @Test func widgetRenameProtectsDraftAndPendingSave() async throws {
        try await dashboard { host, client, root in
            let margin = NSPoint(x: 8, y: 8)
            let clean = try await openRename(host, in: root)
            try click(clean, at: margin)
            try await settle()
            try #require(root.attachedSheet === clean)
            try click(root, at: margin)
            try await settle()
            try #require(root.attachedSheet == nil && host.writes.isEmpty)
            let rename = try await openRename(host, in: root)
            let editor = try #require(rename.firstResponder as? NSTextView)
            let name = "会议 Agenda"
            editor.insertText(name, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            try await settle()
            try capture(rename, "draft")
            for keep in [true, false] {
                try click(root, at: margin)
                try await settle()
                let alert = try #require(rename.attachedSheet)
                try click(rename, at: margin)
                try click(root, at: margin)
                try await settle()
                try #require(root.attachedSheet === rename && rename.attachedSheet === alert)
                #expect(host.writes.isEmpty)
                print("Widget rename", root.windowNumber, rename.windowNumber, alert.windowNumber, "keep", keep)
                try capture(alert, keep ? "keep" : "discard")
                try await choose(L10n.text(keep ? "Keep editing" : "Discard changes"), in: alert)
                if keep {
                    try #require(root.attachedSheet === rename && rename.attachedSheet == nil)
                    #expect((rename.firstResponder as? NSTextView)?.string == name)
                }
            }
            try await wait("Discard") { root.attachedSheet == nil }
            #expect(host.writes.isEmpty && client.widgetLayout.name(host.first) == "Agenda")
            let save = try await openRename(host, in: root)
            let field = try #require(save.firstResponder as? NSTextView)
            #expect(field.string == "Agenda")
            field.insertText(name, replacementRange: NSRange(location: 0, length: field.string.utf16.count))
            host.saving = true
            try await press(L10n.text("Save"), in: save)
            try await wait("Write") { host.writes.count == 1 }
            try click(root, at: margin)
            try await settle()
            try #require(root.attachedSheet === save && save.attachedSheet == nil && client.widgetLayout.busy)
            try capture(save, "pending")
            host.saving = false
            try await wait("Receipt") { !client.widgetLayout.busy && root.attachedSheet == nil }
            #expect(client.widgetLayout.name(host.first) == name && client.widgetLayout.name(host.second) == "Desk")
            #expect(host.writes.count == 1 && client.widgetLayout.message == nil)
            print("Confirmed widget rename, writes", host.writes.count)
        }
    }

    @Test func gallerySourcePickerConsumesBackdropBeforeDashboard() async throws {
        try await dashboard { host, client, root in
            let rect = root.contentLayoutRect.insetBy(dx: 6, dy: 6)
            let edges = [NSPoint(x: rect.minX, y: rect.midY), NSPoint(x: rect.maxX, y: rect.midY),
                         NSPoint(x: rect.minX + 12, y: rect.maxY), NSPoint(x: rect.midX, y: rect.minY)]
            let catalog = WidgetGalleryCatalog(workspace: host.workspace, area: host.area, client: client)
            let row = try #require(catalog.definitions(installationID: nil, query: "").first)
            let id = "widget-gallery-card-" + row.id + "-medium"
            let margin = NSPoint(x: 8, y: 8)
            for (index, edge) in edges.enumerated() {
                try await press("edit-dashboard", in: root)
                let gallery = try #require(root.attachedSheet)
                try #require(!gallery.frame.contains(root.convertPoint(toScreen: edge)))
                try click(gallery, at: margin)
                try await settle()
                try #require(root.attachedSheet === gallery)
                if index < 2 {
                    let view = try #require(gallery.contentView)
                    let search = try #require(searchField(view))
                    try #require(gallery.makeFirstResponder(search))
                    let editor = try #require(search.currentEditor() as? NSTextView)
                    editor.insertText("Agenda", replacementRange: editor.selectedRange())
                    try await settle()
                    try await press(id, in: gallery)
                    let child = try #require(gallery.attachedSheet)
                    try #require(button("widget-gallery-source-" + host.second, in: child) != nil)
                    try capture(child, "source")
                    try click(child, at: margin)
                    try await settle()
                    try #require(gallery.attachedSheet === child)
                    let target = index == 0 ? gallery : root
                    try #require(!child.frame.contains(target.convertPoint(toScreen: margin)))
                    try click(target, at: margin)
                    try click(target, at: margin, count: 2)
                    try await settle()
                    try #require(gallery.attachedSheet == nil && root.attachedSheet === gallery)
                    #expect(button(id, in: gallery) != nil && host.writes.isEmpty)
                    #expect(search.stringValue == "Agenda")
                    print("Widget source", target.windowNumber, child.windowNumber, "returned to", gallery.windowNumber)
                    try capture(gallery, "returned")
                }
                print("Gallery edge", edge, root.windowNumber, gallery.windowNumber)
                try click(root, at: edge)
                try await settle()
                try #require(root.attachedSheet == nil)
                #expect(host.writes.isEmpty && button("edit-dashboard", in: root) != nil)
            }
        }
    }
}
#endif
