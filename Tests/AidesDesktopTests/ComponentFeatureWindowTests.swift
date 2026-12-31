#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Real Area setup with synthetic host data. Service availability is injected
/// separately from membership, the active skill and the activation preview.
@MainActor
struct ComponentFeatureWindowTests {
    private typealias JSON = ComponentJSON
    private let root = ProcessInfo.processInfo.environment["AIDES_FEATURE_WINDOW_DIR"]

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FEATURE_WINDOW_DIR"] != nil))
    func skillIsVisibleAlongsideGroupedServiceApproval() async throws {
        let app = NSApplication.shared
        // Prompt SwiftUI to construct this process's accessibility tree, even
        // though the test window is never ordered onto the user's screen.
        let application = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windows) != .success {
            app.finishLaunching()
        }
        let folder = URL(fileURLWithPath: try #require(root))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "AidesFeatureWindow-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: prefs)
        try await DesktopLocalization.$shared.withValue(localization) {
            for theme in DesktopTheme.allCases {
                prefs.set(theme.rawValue, forKey: DesktopTheme.preferenceKey)
                for dark in [false, true] {
                    localization.language = dark ? .simplifiedChinese : .english
                    try await capture(theme: theme, dark: dark, prefs: prefs, folder: folder)
                }
            }
        }
    }

    private func accessibleTexts(in view: NSView, window: NSWindow) -> Set<String> {
        let application = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windows)
        _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
        var nodes = [view as AnyObject]
        var seen = Set<ObjectIdentifier>()
        var texts = Set<String>()
        while let node = nodes.popLast(), seen.count < 800 {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            // A shared cause now belongs to the affected switches. AppKit
            // exposes SwiftUI's accessibilityHint as AXHelp, while titles
            // and static text can also use AXTitle or AXValue.
            if let label = node.accessibilityLabel?() { texts.insert(label) }
            if let title = node.accessibilityTitle?() { texts.insert(title) }
            if let help = node.accessibilityHelp?() { texts.insert(help) }
            if let value = (node.accessibilityValue?() as Any?) as? String { texts.insert(value) }
            nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return texts
    }

    private func capture(theme: DesktopTheme, dark: Bool, prefs: UserDefaults, folder: URL) async throws {
        let workspace = Workspace(preview: true)
        try #require(workspace.isPreview)
        let device = UUID()
        workspace.deviceID = device
        let area = Area(name: "Coding", icon: .book, sortOrder: 0)
        workspace.state.areas = [area]
        let id = UUID().uuidString
        let service = JSON.object(["id": .string("stream"), "name": .string(ccText("Video search", "视频搜索"))])
        let skill = JSON.object(["id": .string("plan"), "name": .string(ccText("Plan a playlist", "规划播放列表"))])
        let page = JSON.object(["id": .string("results"), "name": .string(ccText("Search results", "搜索结果"))])
        let manifest = JSON.object(["name": .string("Example"), "version": .string("1.0.0"),
                                    "connectors": .array([service]), "skills": .array([skill]), "views": .array([page])])
        let lookup = JSON.object(["id": .string("lookup"), "name": .string(ccText("Search public videos", "搜索公开视频")),
                                  "connection": .string("stream"), "selected": .bool(true),
                                  "available": .bool(false), "reason": .string("account")])
        let declaration = JSON.object(["id": .string("stream"), "origin": .string("https://example.com")])
        let operation = lookup.updating("execution", .object(["adapter": .string("host")]))
        let connector = JSON.object(["operations": .array([operation]), "connections": .array([declaration])])
        let item = JSON.object(["id": .string(id), "generation": .string(UUID().uuidString),
                                "memberAreas": .array([.string(area.id.uuidString)]), "manifest": manifest,
                                "source": .string("local"), "connectors": .object(["stream": connector])])
        let installed = JSON.object(["id": .string(UUID().uuidString), "entry": .string("plan"), "kind": .string("skill"),
                                     "version": .number(1), "enabled": .bool(true), "installation": .string(id),
                                     "area": .string(area.id.uuidString)])
        let catalog = JSON.object(["activationVersion": .number(1), "featureSwitchVersion": .number(1), "revision": .number(2),
                                   "workspaceID": .string(UUID().uuidString), "memberships": .bool(true),
                                   "connections": .array([]), "accountAccess": .object([:]),
                                   "areaEnabled": .bool(true), "installations": .array([item]), "bindings": .array([installed])])
        var toggled = false
        let client = ComponentClient(area: area.id) { request in
            if request["action"] == .string("catalog") { return catalog }
            guard request["action"] == .string("activationPreview") else {
                Issue.record("Inspecting a switch must not apply changes or request account access.")
                throw ServerError.invalidResponse
            }
            toggled = request["intent"]?["enabled"]?["skill:plan"] == .bool(false)
            let active = installed.updating("binding", installed["id"]).updating("status", .string(toggled ? "disabled" : "ready"))
                .updating("unchanged", .bool(!toggled)).updating("shouldDisable", .bool(toggled))
            let blocked = JSON.object(["kind": .string("connector"), "entry": .string("stream"),
                                       "status": .string("needsChoice"), "reason": .string("account"),
                                       "selected": .array([.string("lookup")]), "options": .array([lookup])])
            let waiting = JSON.object(["kind": .string("view"), "entry": .string("results"),
                                       "status": .string("unavailable"), "reason": .string("dependency"),
                                       "dependencies": .array([.string("connector:stream")])])
            return JSON.object(request).updating("featureSwitchVersion", .number(1)).updating("digest", .string("preview")).updating("entries", .array([blocked, active, waiting]))
        }
        await client.refresh()
        let host = ComponentAccountAccess(pairedCallbacks: true, profiles: [], availability: "missingReview")
        let access = ComponentCapabilityServices.resolve(host, item: item, entry: "stream")
        #expect(ComponentAccountDraft.declarations(connector) == [declaration])
        #expect(access == .approval)
        let actions = ComponentSourceActions(item: item, entry: "stream", client: client, canConnect: access.allowsNewAccount)
        #expect(!actions.needsVerification && !actions.connect && !actions.addSource)
        let incomplete = ComponentClient(area: area.id) { _ in catalog.updating("connections", nil) }
        await incomplete.refresh()
        let missing = ComponentSourceActions(item: item, entry: "stream", client: incomplete, canConnect: true)
        #expect(missing.needsVerification && !missing.connect && !missing.addSource)
        let target = try #require(ComponentSetupTarget(item, device: device, reset: workspace.workspaceResetRevision))
        let typography = DesktopTypography(ui: dark ? 20 : 13)
        let size = CGSize(width: dark ? 350 : 740, height: 570)
        let body = Form {
            ComponentActivationSection(workspace: workspace, client: client, item: item, target: target, open: nil,
                                       services: ComponentCapabilityServices(["stream": access]), pending: [])
        }
        .formStyle(.desktopSettings)
        .componentSettingsStyle()
        .frame(width: size.width, height: size.height)
        .background(DesktopPalette(theme: theme, dark: dark).surface.color)
        .desktopColors()
        .defaultAppStorage(prefs)
        .environment(\.desktopTypography, typography)
        .environment(\.locale, L10n.locale)
        .environment(\.colorScheme, dark ? .dark : .light)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let view = NSHostingView(rootView: body)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        func switches(_ parent: NSView) -> [NSSwitch] {
            if let control = parent as? NSSwitch { return [control] }
            return parent.subviews.flatMap { switches($0) }
        }
        let approval = dark ? "等待服务方批准" : "Waiting for service approval"
        let unknown = dark ? "无法核实服务状态。" : "Could not verify service access."
        var texts = Set<String>()
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(50))
            view.layoutSubtreeIfNeeded()
            if switches(view).count < 3 { continue }
            texts = accessibleTexts(in: view, window: window)
            if texts.contains(approval) { break }
        }
        #expect(texts.contains(approval))
        #expect(!texts.contains(unknown))
        #expect(texts.contains(ccText("Connectors", "连接器")))
        #expect(texts.contains(ccText("Skills", "技能")))
        #expect(texts.contains(ccText("Views", "视图")))
        #expect(!texts.contains(ccText("Features", "功能")))
        #expect(!window.isVisible)
        let controls = switches(view)
        #expect(controls.count == 3)
        #expect(controls.filter(\.isEnabled).count == 1)
        let enabledSwitch = controls.first { $0.isEnabled }
        let active = try #require(enabledSwitch)
        #expect(active.state == .on)
        #expect(view.bounds.contains(view.convert(active.bounds, from: active)))
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let name = theme.rawValue + (dark ? "-zh-narrow" : "-en-wide") + ".png"
        try png.write(to: folder.appending(path: name))
        _ = active.accessibilityPerformPress()
        for _ in 0..<20 where !toggled { try await Task.sleep(for: .milliseconds(50)) }
        #expect(toggled)
        #expect(client.bindings == [installed])
    }
}
#endif
