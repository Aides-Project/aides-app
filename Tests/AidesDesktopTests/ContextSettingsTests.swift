import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ContextSettingsTests {
    typealias J = ComponentJSON
    let area = Area(name: "Work · 领域", icon: .book, sortOrder: 0)
    let installation = UUID().uuidString
    let generation = UUID().uuidString
    let connector = UUID().uuidString

    private var item: J {
        .object([
            "id": .string(installation), "generation": .string(generation),
            "manifest": .object(["id": .string("fixture"), "name": .string("Notes · 笔记")]),
            "memberAreas": .array([.string(area.id.uuidString)]),
            "connectors": .object(["source": .object(["operations": .array([
                .object(["id": .string("list"), "execution": .object(["adapter": .string("storage"),
                                                                        "slot": .string("notes")])])
            ])])])
        ])
    }

    private func grant(_ kind: String = "connector", project: UUID? = nil) -> J {
        J.object(["id": .string(kind == "connector" ? connector : UUID().uuidString),
                  "area": .string(area.id.uuidString), "installation": .string(installation),
                  "kind": .string(kind), "entry": .string("source"), "version": .number(1),
                  "projects": .array(project.map { [.string($0.uuidString)] } ?? []),
                  "operations": .array([.string("list")]), "enabled": .bool(true), "configuredEnabled": .bool(true)])
    }

    private func directory(_ rows: [J], bindings: [J] = [], project: UUID? = nil, enabled: Bool = true) -> ComponentClient {
        let snapshot = J.object(["workspaceID": .string(UUID().uuidString), "revision": .number(12),
                                 "memberships": .bool(true), "areaEnabled": .bool(enabled),
                                 "installations": .array(rows), "bindings": .array(bindings)])
        return ComponentClient(area: area.id, project: project) { fields in
            guard fields["action"] == .string("catalog") || fields["action"] == .string("revision") else {
                Issue.record("Settings navigation must not issue changes")
                throw ServerError.invalidResponse
            }
            return snapshot
        }
    }

    @Test func routesSeparateProjectReadOnlySettingsAndAreaEditing() throws {
        let key = ContextInstallation(item)
        #expect(ContextPage.entry(project: nil, initialComponents: false, installation: nil) == .general)
        #expect(ContextPage.entry(project: nil, initialComponents: true, installation: nil) == .components)
        #expect(ContextPage.entry(project: nil, initialComponents: false, installation: key) == .installation(key))
        let project = ContextPage.entry(project: UUID(), initialComponents: false, installation: key)
        #expect(project.sidebar == [.projectComponents, .projectMemory, .checks])
        #expect(ContextPage.components.sidebar == [.general, .components, .data, .rules, .memory])
        var history = ManagementHistory(entry: project)
        #expect(history.leave(.page(.components), available: { _ in true }) == true)
        history.dirty = true
        #expect(history.leave(.page(.installation(key)), available: { _ in true }) == false)
        #expect(history.page == .components)
        let pending = try #require(history.pending)
        #expect(history.leave(pending, discarding: true, available: { _ in false }) == false)
        #expect(history.dirty && history.pending == nil)
        let back = try #require(history.target(.back, available: { _ in true }))
        #expect(history.leave(back, discarding: true, available: { _ in true }) == true)
        #expect(history.page == .projectComponents)
    }

    @Test func sameNameReinstallDuplicateAndRemovalCannotRedirectADeepLink() async {
        let other = item.updating("id", .string(UUID().uuidString))
        let key = ContextInstallation(item)
        let valid = directory([other, item])
        await valid.refresh()
        #expect(key.resolve(in: valid) == item)
        for items in [[other], [item, item], [item.updating("generation", .string(UUID().uuidString))],
                      [item.updating("memberAreas", .array([]))]] {
            let client = directory(items)
            await client.refresh()
            #expect(key.resolve(in: client) == nil)
        }
    }

    @Test func memberEditorIsBoundToOnePresentationAndConnection() async throws {
        let workspace = Workspace(preview: true)
        workspace.state.areas = [area]
        workspace.deviceID = UUID()
        let client = directory([item])
        let project = directory([item], project: UUID())
        let replacement = directory([item])
        await client.refresh()
        await project.refresh()
        await replacement.refresh()
        func editor(_ directory: ComponentClient, _ row: J) -> ContextMemberPresentation? {
            ContextMemberPresentation(workspace: workspace, area: area.id, client: directory, item: row)
        }
        let first = try #require(editor(client, item))
        let second = try #require(editor(client, item))
        #expect(first.id != second.id && first.key == second.key)
        #expect(first.isCurrent(workspace, client))
        #expect(!first.isCurrent(workspace, replacement))
        #expect(!first.isCurrent(workspace, project))
        #expect(editor(project, item) == nil)
        #expect(editor(client, item.updating("generation", .string(UUID().uuidString))) == nil)
        #expect(editor(client, item.updating("memberAreas", .array([]))) == nil)
        client.invalidate()
        #expect(first.sameScope(workspace, client) && !first.isCurrent(workspace, client))
        await client.refresh()
        #expect(first.isCurrent(workspace, client))
        workspace.deviceID = UUID()
        #expect(!first.sameScope(workspace, client))
        workspace.state.areas = []
        #expect(editor(client, item) == nil)
    }

    @Test func memberSheetHistoryAndDraftStaySeparateFromTheGrid() throws {
        let key = ContextInstallation(item)
        var parent = ManagementHistory(entry: ContextPage.general)
        #expect(parent.leave(.page(.components), available: { _ in true }) == true)
        parent.offset = 245
        var child = ManagementHistory(entry: ContextPage.installation(key))
        child.dirty = true
        #expect(child.leave(.close, available: { _ in true }) == false)
        #expect(child.pending == .close && child.dirty)
        child.pending = nil
        child.blocked = true
        #expect(child.leave(.close, available: { _ in true }) == false)
        child.blocked = false
        #expect(child.leave(.page(.accounts(nil)), available: { _ in true }) == false)
        let pending = try #require(child.pending)
        #expect(child.leave(pending, discarding: true, available: { _ in true }) == true)
        let back = try #require(child.target(.back, available: { _ in true }))
        #expect(child.leave(back, available: { _ in true }) == true)
        #expect(child.page == .installation(key))
        #expect(child.leave(.close, available: { _ in true }) == true)
        #expect(parent.page == .components && parent.offset == 245)
        #expect(parent.previous(ifMatching: .general) == 0)
        #expect(parent.target(.forward, available: { _ in true }) == nil)
    }

    @Test func projectSummaryNarrowsOperationsToThoseAvailableOnTheConnection() {
        let selected = grant().updating("operations", .array([.string("list"), .string("comment")]))
        let current = selected.updating("availableOperations", .array([.string("comment"), .string("write")]))
        #expect(ComponentStatusRow.effectiveOperations(selected) == ["list", "comment"])
        #expect(ComponentStatusRow.effectiveOperations(current) == ["comment"])
        #expect(ComponentStatusRow.effectiveOperations(selected.updating("availableOperations", .array([]))).isEmpty)
    }

    @Test func projectsSeeEffectiveBindingsOnly() async {
        let id = UUID()
        let permitted = grant(project: id)
        let denied = grant(project: id).updating("enabled", .bool(false))
        let rows = [permitted, grant(project: UUID()), denied, grant().updating("area", .string(UUID().uuidString))]
        for enabled in [true, false] {
            let client = directory([item], bindings: rows, project: id, enabled: enabled)
            await client.refresh()
            #expect(ComponentStatusRow.projectGrants(for: item, in: client) == (enabled ? [permitted] : []))
        }
    }

    @Test func brokenWidgetIsOnlyARepairCardAndHiddenOrRevokedWidgetsRemainHidden() async {
        let widget = grant("widget").updating("connector", .string(connector)).updating("connectorVersion", .number(1))
        let detached = grant("widget").updating("enabled", .bool(false)).updating("order", .number(1))
        let hidden = grant("widget").updating("widgetLayout", .object(["hidden": .bool(true)]))
        let disabled = grant("widget").updating("enabled", .bool(false)).updating("configuredEnabled", .bool(false))
        let rows = [grant(), widget, detached, hidden, disabled, grant("widget", project: UUID())]
        let client = directory([item], bindings: rows)
        await client.refresh()
        #expect(DashboardWidgetAccess.visible(client) == [detached, widget])
        #expect(DashboardWidgetAccess.needsRepair(widget, in: client))
        #expect(DashboardWidgetAccess.needsRepair(detached, in: client))
        #expect(!client.pages("widget").contains(detached))
        let paused = directory([item], bindings: rows, enabled: false)
        await paused.refresh()
        #expect(DashboardWidgetAccess.visible(paused).isEmpty)
    }

    @Test func settingsPromptsAreBilingual() {
        for key in ["Area details", "No components added",
                    "Use 1 to 80 characters after trimming spaces.", "Unavailable in this project",
                    "Choose an Area for this project", "Remove folder access?", "Area data",
                    "Check the source and page for this widget."] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        }
    }
}

#if DEBUG
extension ContextSettingsTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CONTEXT_SETTINGS_EVIDENCE"] != nil))
    func isolatedAreaSettingsWindows() async throws {
        let output = try #require(ProcessInfo.processInfo.environment["AIDES_CONTEXT_SETTINGS_EVIDENCE"])
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "context-settings." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: preferences)
        let workspace = Workspace(preview: true)
        workspace.state.areas = [area]
        workspace.deviceID = UUID()
        _ = NSApplication.shared
        try await DesktopLocalization.$shared.withValue(local) {
            for (width, height, font, components, dark) in [
                (1160, 780, 13, false, false), (820, 522, 13, true, true),
                (570, 420, 13, false, true), (571, 420, 13, true, false),
                (550, 440, 13, true, false), (650, 440, 20, false, false),
                (320, 300, 20, false, true)
            ] {
                for language in [AppLanguage.english, .simplifiedChinese] {
                    local.language = language
                    let type = DesktopTypography(ui: font)
                    let client = directory([item, item.updating("id", .string(UUID().uuidString))])
                    await client.refresh()
                    let size = NSSize(width: width, height: height)
                    let root = ContextManagement(workspace: workspace, areaID: area.id, projectID: nil, installation: nil,
                                                 initialComponents: components, directory: client)
                        .frame(width: size.width, height: size.height)
                        .defaultAppStorage(preferences)
                        .environment(\.desktopTypography, type)
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .environment(\.desktopAccent, DesktopAccent(dark ? .orange : .blue))
                        .font(type.uiFont(.body))
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    let view = NSHostingView(rootView: root)
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(180))
                    view.layoutSubtreeIfNeeded()
                    #expect(!window.isVisible && view.bounds.size == size)
                    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let data = try #require(bitmap.representation(using: .png, properties: [:]))
                    let name = (components ? "components" : "area") + "-\(width)-\(font)-" + language.rawValue
                    try data.write(to: folder.appending(path: name + (dark ? "-dark" : "-light") + ".png"))
                }
            }
        }
    }
}
#endif

#if DEBUG
extension ContextSettingsTests {
    /// Exercise real SwiftUI controls through this process's accessibility tree.
    /// The nonactivating panel is never shown to the user or sent physical input.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CONTEXT_SETTINGS_EVIDENCE"] != nil))
    func nativeSettingsNavigationAndProjectChecks() async throws {
        let output = try #require(ProcessInfo.processInfo.environment["AIDES_CONTEXT_SETTINGS_EVIDENCE"])
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "context-navigation." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: preferences)
        let workspace = Workspace(preview: true)
        let project = Project(name: "Planning · 计划", areaID: area.id)
        workspace.state.areas = [area]
        workspace.state.projects = [project]
        workspace.deviceID = UUID()
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        try await DesktopLocalization.$shared.withValue(local) {
            for narrow in [false, true] {
                let size = NSSize(width: narrow ? 550 : 980, height: 560)
                local.language = narrow ? .simplifiedChinese : .english
                let type = DesktopTypography(ui: narrow ? 18 : 13)
                let projectID = narrow ? project.id : nil
                let client = directory([item], bindings: [grant()], project: projectID)
                await client.refresh()
                let root = ContextManagement(workspace: workspace, areaID: area.id, projectID: projectID,
                                             installation: nil, initialComponents: false, directory: client)
                    .frame(width: size.width, height: size.height).defaultAppStorage(preferences)
                    .environment(\.desktopTypography, type)
                    .environment(\.colorScheme, narrow ? .dark : .light)
                    .desktopUIFont(.body).buttonStyle(.desktopFlat)
                let window = NSPanel(contentRect: .init(origin: .zero, size: size),
                                     styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: narrow ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                window.ignoresMouseEvents = true
                window.alphaValue = 0
                let host = NSHostingView(rootView: root)
                window.contentView = host
                window.orderBack(nil)
                defer { window.close() }

                @MainActor func control(_ id: String) async throws -> AnyObject {
                    let end = ContinuousClock.now + .seconds(3)
                    var found = Set<String>()
                    repeat {
                        try await Task.sleep(for: .milliseconds(90))
                        let top = window.attachedSheet ?? window
                        guard let surface = top.contentView else { continue }
                        surface.layoutSubtreeIfNeeded()
                        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                        _ = surface.accessibilityHitTest(top.convertPoint(toScreen: .init(x: 20, y: 20)))
                        var seen = Set<ObjectIdentifier>()
                        var nodes: [AnyObject] = [surface]
                        while let node = nodes.popLast(), seen.count < 800 {
                            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                            if let key = node.accessibilityIdentifier?() {
                                if key == id { return node }
                                found.insert(key)
                            }
                            nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                        }
                    } while ContinuousClock.now < end
                    Issue.record("Missing \(id) among \(found.sorted())")
                    throw ServerError.invalidResponse
                }
                @MainActor func press(_ id: String) async throws {
                    let button = try await control(id)
                    try #require(button.accessibilityPerformPress?() == true)
                    try await Task.sleep(for: .milliseconds(150))
                }
                @MainActor func checkToolbar() async throws {
                    // A second layout pass can update toolbar controls independently
                    // of the page heading. Check the actual AX strings in both passes.
                    for (id, title) in [("done", narrow ? "完成" : "Done"),
                                        ("arrow.left", narrow ? "返回" : "Back")] {
                        let button = try await control("context-settings-" + id)
                        let labels = [button.accessibilityTitle?(), button.accessibilityLabel?()].compactMap { $0 }
                        #expect(labels.contains(title))
                    }
                }
                @MainActor func capture(_ name: String) throws {
                    host.layoutSubtreeIfNeeded()
                    let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: image)
                    let data = try #require(image.representation(using: .png, properties: [:]))
                    try data.write(to: folder.appending(path: name + ".png"))
                }
                if narrow {
                    _ = try await control("project-area-settings")
                    try await checkToolbar()
                    try capture("project-550-zh-Hans-dark")
                    try await press("context-settings-sidebar.left")
                    try await press("context-settings-checklist")
                    _ = try await control("context-project-checks")
                    try await checkToolbar()
                    try capture("project-checks-550-zh-Hans-dark")
                    try await press("context-settings-arrow.left")
                    _ = try await control("project-area-settings")
                } else {
                    try await checkToolbar()
                    try await press("context-settings-square.stack.3d.up")
                    _ = try await control("area-add-components")
                    _ = try await control("context-area-members")
                    try capture("members-980-en-light")
                    for exit in ["done", "arrow.left"] {
                        try await press("area-manage-" + installation)
                        _ = try await control("context-member-settings-done")
                        try await press("context-member-settings-" + exit)
                        _ = try await control("area-add-components")
                        #expect(client.members == [item])
                    }
                    try await press("context-settings-arrow.left")
                    _ = try await control("context-settings-arrow.right")
                    try await press("context-settings-arrow.right")
                    _ = try await control("area-add-components")
                }
                #expect(window.attachedSheet == nil)
            }
        }
    }
}
#endif
