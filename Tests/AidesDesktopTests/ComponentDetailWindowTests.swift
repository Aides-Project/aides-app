#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentDetailWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SETTINGS_EVIDENCE"] != nil))
    func areaDetailAndScopedBindingInHiddenWindows() async throws {
        _ = NSApplication.shared
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_SETTINGS_EVIDENCE"])
        let output = URL(fileURLWithPath: root).appending(path: "component-detail")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "test.component.detail." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: defaults)
        let workspace = Workspace(preview: true)
        try #require(workspace.isPreview)
        let area = Area(name: "Planning · 计划", icon: .book, sortOrder: 0)
        workspace.state.areas = [area]
        workspace.state.projects = []
        workspace.deviceID = UUID()
        let entry = ComponentJSON.object(["id": .string("agenda"), "name": .string("Agenda · 日程")])
        let form = ComponentJSON.object(["type": .string("object"), "properties": .object([
            "location": .object(["type": .string("string"), "title": .string("Location · 地点")]),
            "required": .object(["type": .string("boolean"), "title": .string("Show duration · 显示时长")])])])
        let connector = ComponentJSON.object(["configuration": form, "operations": .array([
            .object(["id": .string("list"), "name": .string("Read · 查阅")]),
            .object(["id": .string("save"), "name": .string("Save · 保存")])])])
        let package = ComponentJSON.object(["id": .string(UUID().uuidString), "generation": .string(UUID().uuidString),
            "memberAreas": .array([.string(area.id.uuidString)]), "source": .string("local"),
            "connectors": .object(["agenda": connector]),
            "manifest": .object(["id": .string("sample"), "name": .string("Schedule · 日历"), "version": .string("1.0.0"),
               "description": .string("Team schedule · 团队日程"), "connectors": .array([entry]), "skills": .array([entry])])])
        let first = ComponentJSON.object(["id": .string(UUID().uuidString), "version": .number(1), "area": .string(area.id.uuidString),
            "name": .string("Planning · 计划"), "entry": .string("agenda"), "kind": .string("connector"),
            "installation": .string(package.fieldID), "enabled": .bool(true), "operations": .array([.string("list")])])
        let second = first.updating("id", .string(UUID().uuidString))
        let catalog = ComponentJSON.object(["workspaceID": .string(UUID().uuidString), "memberships": .bool(true),
            "revision": .number(12), "areaEnabled": .bool(true), "installations": .array([package]),
            "bindings": .array([first, second])])
        let target = try #require(ComponentSetupTarget(package, device: workspace.deviceID, reset: workspace.workspaceResetRevision))
        try await DesktopLocalization.$shared.withValue(language) {
            for (locale, dark, ui, width, height) in [
                (AppLanguage.english, false, 13, 820, 522), (.simplifiedChinese, true, 20, 550, 522),
                (.english, true, 20, 320, 300), (.simplifiedChinese, false, 13, 1160, 780)
            ] {
                language.language = locale
                let typography = DesktopTypography(ui: ui)
                let size = CGSize(width: width, height: height)
                let client = ComponentClient(area: area.id) { fields in
                    guard [.string("catalog"), .string("revision")].contains(fields["action"] ?? .null) else {
                        Issue.record("Opening a detail must not contact an external service or change permissions")
                        throw ServerError.invalidResponse
                    }
                    return catalog
                }
                await client.refresh(force: true)
                @MainActor func capture(_ name: String, _ content: some View) async throws {
                    let body = content.frame(width: size.width, height: size.height)
                        .defaultAppStorage(defaults)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .buttonStyle(.desktopFlat)
                        .desktopColors()
                        .font(typography.uiFont(.body))
                        .environment(\.desktopTypography, typography)
                        .environment(\.locale, L10n.locale)
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let window = NSWindow(contentRect: .init(origin: .zero, size: size),
                                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    defer { window.close() }
                    let view = NSHostingView(rootView: body)
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(180))
                    view.layoutSubtreeIfNeeded()
                    #expect(!window.isVisible)
                    #expect(view.bounds.size == size)
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let data = try #require(image.representation(using: .png, properties: [:]))
                    try data.write(to: output.appending(path: "\(name)-\(locale.rawValue)-\(width).png"))
                }
                let draft = try #require(ComponentBindingSession(client: client, revision: 12, item: package,
                                                                 entry: entry, kind: "connector", existing: second))
                try await capture("editor", ComponentBindingEditor(workspace: workspace, client: client, revision: draft.revision,
                    item: draft.item, entry: draft.entry, draft: draft.draft, close: {}))
                try await capture("detail", ComponentSettings(workspace: workspace, areaID: area.id,
                    installationID: package.fieldID, setup: target, client: client, open: { _ in Issue.record("Unexpected route") }))
            }
        }
    }
}
#endif
