#if DEBUG
import AidesCore
import AppKit
import Darwin
import SwiftUI
import Testing
@testable import AidesDesktop

/// Only the transport is synthetic. Check the real Dashboard and its AppKit
/// sheets, including disabled AX elements and hit-tested contextual menus.
@MainActor @Suite(.serialized)
struct DashboardGridWindowTests {
    private typealias JSON = ComponentJSON

    @MainActor private final class Host {
        enum Scene { case empty, pair, sizes, unavailable }
        let workspace = Workspace(preview: true)
        let area = Area(name: "Studio", icon: .book, sortOrder: 0)
        let workspaceID = UUID().uuidString, installation = UUID().uuidString
        let generation = UUID().uuidString, retired = UUID().uuidString
        let first = UUID().uuidString, second = UUID().uuidString, view = UUID().uuidString
        var scene: Scene
        var revision = 1
        var requests = [JSON]()
        var navigation = [WorkspacePage]()

        init(_ scene: Scene) {
            self.scene = scene
            workspace.state.areas = [area]
            workspace.deviceID = UUID()
        }

        private func card(_ id: String, _ size: WidgetGridSize, _ row: Int, _ column: Int) -> JSON {
            let instance = WidgetGridItem.instanceID(bindingID: id, size: size)
            return .object([
                "id": .string(instance), "binding": .string(id), "size": .string(size.rawValue),
                "generation": .string(scene == .unavailable && id == second ? retired : generation),
                "row": .number(Double(row)), "column": .number(Double(column)),
                "name": .string(id == first ? "Agenda" : "Desk"), "version": .number(1),
                "hidden": .bool(false), "placeholder": .bool(scene == .unavailable)
            ])
        }

        private var cards: [JSON] {
            switch scene {
            case .empty: []
            case .pair: [card(first, .small, 0, 0), card(second, .small, 0, 1)]
            case .sizes: [card(first, .small, 0, 0), card(first, .medium, 0, 1), card(first, .large, 1, 0)]
            case .unavailable: [card(first, .small, 0, 0), card(first, .medium, 0, 1), card(second, .large, 1, 0)]
            }
        }

        private func binding(_ id: String) -> JSON {
            let page = id == view
            let base = JSON.object([
                "id": .string(id), "area": .string(area.id.uuidString), "installation": .string(installation),
                "kind": .string(page ? "view" : "widget"), "entry": .string(page ? "calendar" : "agenda"),
                "name": .string(page ? "Calendar" : "Agenda"), "version": .number(1),
                "configuredEnabled": .bool(true), "enabled": .bool(true), "projects": .array([])
            ])
            return base.updating("widgetLayout", cards.first { $0.text("binding") == id })
        }

        private var catalog: JSON {
            let package = JSON.object([
                "id": .string(installation), "generation": .string(generation), "source": .string("github"),
                "official": .bool(true), "memberAreas": .array([.string(area.id.uuidString)]),
                "widgetTemplates": .object(["agenda": .object(["legacyKind": .string("events")])]),
                "manifest": .object([
                    "id": .string("calendar"), "name": .string("Calendar"), "version": .string("1.0.0"),
                    "views": .array([.object(["id": .string("calendar"), "name": .string("Calendar")])]),
                    "widgets": .array([.object(["id": .string("agenda"), "name": .string("Agenda")])])
                ])
            ])
            let ids = scene == .empty ? [] : scene == .sizes ? [first, view] : [first, second, view]
            return .object([
                "workspaceID": .string(workspaceID), "revision": .number(Double(revision)), "memberships": .bool(true),
                "componentsAlwaysOn": .number(1), "areaEnabled": .bool(true), "activationVersion": .number(1),
                "featureSwitchVersion": .number(1), "bindings": .array(ids.map(binding)),
                "installations": .array(scene == .empty ? [] : [package]), "widgetRevision": .number(0),
                "widgetGrid": .object(["version": .number(3), "areaRevision": .number(0), "items": .array(cards),
                                       "columns": .number(4)])
            ])
        }

        func client() -> ComponentClient {
            ComponentClient(area: area.id) { [self] fields in
                let request = JSON.object(fields)
                requests.append(request)
                try #require(request.text("area") == area.id.uuidString)
                switch request.text("action") {
                case "catalog": return catalog
                case "page":
                    let source = request.text("binding")
                    try #require(scene == .pair || scene == .sizes)
                    try #require(source == first || (scene == .pair && source == second))
                    return .object(["page": .object([
                        "title": .string("Agenda"), "target": .string("calendar"),
                        "layout": .array([.object(["type": .string("text"), "text": .string("09:30")])])
                    ])])
                default:
                    Issue.record("Unexpected Dashboard action: \(request.text("action"))")
                    throw ServerError.invalidResponse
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

    private func dashboard(_ scene: Host.Scene, large: Bool = false,
                           _ run: (Host, ComponentClient, NSWindow) async throws -> Void) async throws {
        let app = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            app.finishLaunching()
        }
        let host = Host(scene)
        try #require(host.workspace.isPreview)
        let client = host.client()
        await client.refresh()
        let session = try #require(AreaSession(preview: host.workspace, client: client))
        let language = DesktopLocalization.shared.language
        let view = AreaDashboard(workspace: host.workspace, area: host.area, session: session, selection: .dashboard,
                                 show: { host.navigation.append($0) },
                                 openSettings: { Issue.record("Unexpected settings") })
            .environment(\.scenePhase, .active)
            .environment(\.appearsActive, true)
            .environment(\.desktopTypography, DesktopTypography(ui: large ? 20 : 13))
            .environment(\.locale, language.locale)
            .environment(\.layoutDirection, language.layoutDirection)
            .desktopColors().background(Color(nsColor: .windowBackgroundColor))
        let size = scene == .pair ? CGSize(width: 1300, height: 920) : CGSize(width: 952, height: 824)
        let window = DashboardWindow(contentRect: NSRect(origin: .zero, size: size),
                                     styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: view)
        window.appearance = NSAppearance(named: large ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet {
                if let child = sheet.attachedSheet { sheet.endSheet(child) }
                window.endSheet(sheet)
            }
            window.close()
            session.invalidate()
        }
        try await wait("Dashboard") { button("edit-dashboard", in: window) != nil && client.widgetLayout.canEdit }
        try await settle()
        try await run(host, client, window)
        #expect(host.requests.allSatisfy { ["catalog", "page"].contains($0.text("action")) })
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(420)) }

    private func wait(_ step: String, until ready: () -> Bool) async throws {
        for _ in 0..<60 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(80))
        }
        try #require(ready(), "\(step)")
    }

    private func nodes(in window: NSWindow) -> [AnyObject] {
        guard let view = window.contentView else { return [] }
        view.layoutSubtreeIfNeeded()
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = view.accessibilityHitTest(window.convertPoint(toScreen: NSPoint(x: 20, y: 20)))
        var queue: [AnyObject] = [view], elements = [AnyObject]()
        var seen = Set<ObjectIdentifier>()
        while let node = queue.popLast() {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            elements.append(node)
            queue += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return elements
    }

    private func label(_ node: AnyObject) -> String {
        if let text = node.accessibilityLabel?(), !text.isEmpty { return text }
        if let text = node.accessibilityTitle?(), !text.isEmpty { return text }
        if node.accessibilityRole?() == .staticText, let text: String = node.accessibilityValue?() { return text }
        return ""
    }

    private func button(_ name: String, in window: NSWindow) -> AnyObject? {
        nodes(in: window).first {
            $0.accessibilityRole?() == .button && $0.isAccessibilityEnabled?() != false &&
                ($0.accessibilityIdentifier?() == name || label($0) == name)
        }
    }

    private func press(_ name: String, in window: NSWindow) async throws {
        try await wait(name) { button(name, in: window) != nil }
        let action = try #require(button(name, in: window))
        try #require(action.accessibilityPerformPress?() == true)
        try await settle()
    }

    private func capture(_ window: NSWindow, _ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_DASHBOARD_EVIDENCE"] else { return }
        try #require(path.hasPrefix("/"))
        let directory = URL(fileURLWithPath: path, isDirectory: true).appending(path: DesktopLocalization.shared.language.rawValue)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let bytes = try #require(image.representation(using: .png, properties: [:]))
        try bytes.write(to: directory.appending(path: name + ".png"), options: .withoutOverwriting)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_GALLERY"] == "1"))
    func noInstallationsStillOpenTheGalleryAndReturnToOneDashboardAction() async throws {
        try await dashboard(.empty) { host, client, window in
            try await wait("Four columns") { client.widgetLayout.grid?.columns == 4 }
            try checkActions(window, expected: [])
            try capture(window, "empty-dashboard")
            try await press("edit-dashboard", in: window)
            let sheet = try #require(window.attachedSheet)
            try await wait("Component Center") { button("widget-gallery-center", in: sheet) != nil }
            try capture(sheet, "empty-widget-gallery")
            try await press("widget-gallery-done", in: sheet)
            try await wait("Dashboard") { window.attachedSheet == nil && button("edit-dashboard", in: window) != nil }
            window.setContentSize(NSSize(width: 380, height: 470))
            try await wait("Two columns") { client.widgetLayout.grid?.columns == 2 }
            try checkActions(window, expected: [])
            try capture(window, "empty-dashboard-narrow")
            window.setContentSize(NSSize(width: 952, height: 640))
            try await wait("Four columns") { client.widgetLayout.grid?.columns == 4 }
            #expect(host.requests.map { $0.text("action") } == ["catalog"])
            #expect(host.navigation.isEmpty)
        }
    }

    /// Count every button (including disabled controls), plus custom actions
    /// that could otherwise survive without a visible button.
    private func checkActions(_ window: NSWindow, expected: [String]) throws {
        let all = nodes(in: window)
        let actions = all.filter { $0.accessibilityRole?() == .button }
        let editors = actions.filter { $0.accessibilityIdentifier?() == "edit-dashboard" }
        try #require(editors.count == 1)
        #expect(label(editors[0]).contains(L10n.text("Edit widgets")))
        let others = actions.filter { $0.accessibilityIdentifier?() != "edit-dashboard" }
        let actual = others.map(label)
        #expect(actual.sorted() == expected.sorted())
        let commands = all.flatMap { $0.accessibilityCustomActions?() ?? [] }.map(\.name)
        #expect(commands.isEmpty)
        #expect(!all.contains { $0.accessibilityRole?() == .menuButton || $0.accessibilityRole?() == .popUpButton })
    }

    private func checkMenu(at node: AnyObject, in window: NSWindow) throws {
        let root = try #require(window.contentView)
        let rect = try #require(node.accessibilityFrame?())
        let point = window.convertPoint(fromScreen: CGPoint(x: rect.midX, y: rect.midY))
        let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        let hit = try #require(root.hitTest(root.convert(point, from: nil)))
        var candidate: NSView? = hit
        while let view = candidate, view.window === window {
            let items = view.menu(for: event)?.items.map(\.title) ?? []
            #expect(items.isEmpty)
            if view === root { break }
            candidate = view.superview
        }
    }

    private func checkCards(large: Bool) async throws {
        try await dashboard(.sizes, large: large) { host, client, window in
            let layout = client.widgetLayout
            let grid = try #require(layout.grid)
            try #require(grid.items.count == 3 && grid.items.allSatisfy { $0.bindingID == host.first && !$0.hidden })
            try #require(Set(grid.items.map(\.size)) == Set(WidgetGridSize.allCases))
            try await wait("Three cards from one source") {
                nodes(in: window).filter { label($0).contains("09:30") }.count == 3
            }
            try checkActions(window, expected: ["Agenda", "Agenda", "Agenda"])
            try capture(window, "sizes")
            let cells = nodes(in: window).filter { label($0).contains("09:30") }
            let links = nodes(in: window).filter { $0.accessibilityRole?() == .button && label($0) == "Agenda" }
            try #require(cells.count == 3 && links.count == 3)
            for node in cells + links { try checkMenu(at: node, in: window) }
            // No system event source, key window or global menu involved.
            let before = host.requests
            for (code, text) in [(123, "\u{F702}"), (124, "\u{F703}"), (125, "\u{F701}"), (126, "\u{F700}")] {
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: [.option, .command, .numericPad, .function],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false,
                    keyCode: UInt16(code)))
                window.sendEvent(event)
            }
            try await settle()
            #expect(layout.grid == grid && !layout.busy && host.requests == before)
            #expect(host.navigation.isEmpty && window.attachedSheet == nil)
            for link in links { try #require(link.accessibilityPerformPress?() == true) }
            try await wait("Open the bound view") { host.navigation.count == 3 }
            #expect(host.navigation == Array(repeating: .component(host.view), count: 3))

            host.scene = .unavailable
            host.revision += 1
            await client.refresh(force: true)
            let setup = try #require(WidgetFaceState.setup.caption(language: DesktopLocalization.shared.language))
            try await wait("Static setup labels") {
                nodes(in: window).filter { label($0).contains(setup) }.count >= 2
            }
            try await settle()
            try checkActions(window, expected: [])
            let denied = WidgetGridItem.instanceID(bindingID: host.second, size: .large)
            #expect(DashboardGridCards(client).content(denied) == .unavailable)
            let texts = nodes(in: window).map(label)
            #expect(!texts.contains { $0.contains("09:30") || $0.contains("Desk") })
            #expect(host.requests.dropFirst(before.count).map { $0.text("action") } == ["catalog"])
            try capture(window, "unavailable")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_GALLERY"] == "1" ||
                       ProcessInfo.processInfo.environment["AIDES_TEST_ACTION_MENU"] == "1"))
    func fixedSizesKeepNavigationAndStaticSetupStatus() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["AIDES_LANGUAGE_WINDOWS"] != nil else {
            try await checkCards(large: false)
            return
        }
        // AppKit can redraw outside task-local scopes. Exercise language
        // changes only in a separate process with its own preferences.
        let home = try #require(env["HOME"])
        try #require(home.hasPrefix("/private/tmp/aides-language-windows-home.") && env["CFFIXED_USER_HOME"] == home)
        try #require((home as NSString).deletingLastPathComponent == "/private/tmp")
        let path = try #require(realpath(NSHomeDirectory(), nil))
        defer { free(path) }
        try #require(String(cString: path) == home)
        let domain = try #require(DesktopLocalization.isolatedWindowDomain)
        let defaults = try #require(DesktopLocalization.isolatedWindowPreferences)
        defer { defaults.removePersistentDomain(forName: domain) }
        let languages = AppLanguage.allCases
        try #require(Set(["en", "zh-Hans", "zh-Hant", "fr", "es", "ja", "ar"]).isSubset(of: languages.map(\.rawValue)))
        for language in languages {
            DesktopLocalization.shared.language = language
            try await checkCards(large: language != .english)
            print("Dashboard and unavailable widgets:", language.rawValue)
        }
    }

    private func click(_ window: NSWindow, at point: NSPoint, count: Int = 1) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: count, pressure: 1))
            NSApp.sendEvent(event)
        }
    }

    private func searchField(_ root: NSView) -> NSTextField? {
        if let field = root as? NSTextField, field.isEditable { return field }
        for child in root.subviews {
            if let field = searchField(child) { return field }
        }
        return nil
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_GALLERY"] == "1" ||
                       ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
    func gallerySourcePickerConsumesBackdropBeforeDashboard() async throws {
        try await dashboard(.pair) { host, client, root in
            let rect = root.contentLayoutRect.insetBy(dx: 6, dy: 6)
            let edges = [NSPoint(x: rect.minX, y: rect.midY), NSPoint(x: rect.maxX, y: rect.midY),
                         NSPoint(x: rect.minX + 12, y: rect.maxY), NSPoint(x: rect.midX, y: rect.minY)]
            let catalog = WidgetGalleryCatalog(workspace: host.workspace, area: host.area, client: client)
            let row = try #require(catalog.definitions(installationID: nil, query: "").first)
            let id = "widget-gallery-card-" + row.id + "-medium"
            let source = WidgetGridItem.instanceID(bindingID: host.second, size: .medium)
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
                    try #require(button("widget-gallery-source-" + source, in: child) != nil)
                    if index == 0 { try capture(child, "source") }
                    try click(child, at: margin)
                    try await settle()
                    try #require(gallery.attachedSheet === child)
                    let target = index == 0 ? gallery : root
                    try #require(!child.frame.contains(target.convertPoint(toScreen: margin)))
                    try click(target, at: margin)
                    try click(target, at: margin, count: 2)
                    try await settle()
                    try #require(gallery.attachedSheet == nil && root.attachedSheet === gallery)
                    #expect(button(id, in: gallery) != nil && !client.widgetLayout.busy)
                    #expect(search.stringValue == "Agenda")
                    print("Widget source", target.windowNumber, child.windowNumber, "returned to", gallery.windowNumber)
                    if index == 0 { try capture(gallery, "returned") }
                }
                if index == 2 {
                    try await press(id, in: gallery)
                    let child = try #require(gallery.attachedSheet)
                    try #require(button("widget-gallery-source-" + source, in: child) != nil)
                    let picker = WidgetGalleryPlacement(workspace: host.workspace, area: host.area,
                                                        client: client, definition: row, size: .medium)
                    let old = try #require(picker.choices.first { $0.id == source && $0.action == .add })
                    host.revision += 1
                    await client.refresh(force: true)
                    try await wait("Withdraw expired sources") {
                        button("widget-gallery-source-" + source, in: child) == nil &&
                            nodes(in: child).contains {
                                label($0) == L10n.text("Sources changed. Return to the gallery to review them.")
                            }
                    }
                    #expect(picker.perform(old) == .unavailable)
                    #expect(client.widgetLayout.grid?[source] == nil)
                    try capture(child, "source-expired")
                    try await press(L10n.text("Cancel"), in: child)
                    try #require(gallery.attachedSheet == nil && root.attachedSheet === gallery)
                }
                print("Gallery edge", edge, root.windowNumber, gallery.windowNumber)
                try click(root, at: edge)
                try await settle()
                try #require(root.attachedSheet == nil)
                #expect(host.navigation.isEmpty && button("edit-dashboard", in: root) != nil)
            }
        }
    }
}
#endif
