#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Opt in with AIDES_APPEARANCE_EVIDENCE in a dedicated test process. Only
/// that process's appearance is changed. No workspace, display or AX capture.
@MainActor
struct AppearanceMatrixTests {
    private final class Reading {
        var palette: DesktopPalette?
        var fonts: DesktopTypography?
    }

    private struct Probe: NSViewRepresentable {
        let reading: Reading

        func makeNSView(context: Context) -> NSView { NSView() }
        func updateNSView(_ view: NSView, context: Context) {
            reading.palette = context.environment.desktopPalette
            reading.fonts = context.environment.desktopTypography
        }
    }

    @MainActor private final class Surface {
        let reading = Reading()
        let window: NSWindow
        let host: NSView
        let size: CGSize

        init(_ view: some View, size: CGSize, defaults: UserDefaults) {
            self.size = size
            let root = view.frame(width: size.width, height: size.height)
                .background(Probe(reading: reading).allowsHitTesting(false).accessibilityHidden(true))
                .desktopWindowStyle()
                .defaultAppStorage(defaults)
            host = NSHostingView(rootView: root)
            window = NSWindow(contentRect: .init(origin: .zero, size: size),
                              styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
        }

        func control<T: NSView>(_ type: T.Type, id: String) throws -> T {
            var pending = [host]
            while let item = pending.popLast() {
                if let result = item as? T, result.accessibilityIdentifier() == id { return result }
                pending += item.subviews
            }
            throw MissingControl(id: id)
        }

        struct MissingControl: Error { let id: String }

        func save(_ name: String, in directory: URL) throws {
            host.layoutSubtreeIfNeeded()
            #expect(!window.isVisible)
            #expect(host.bounds.size == size)
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let png = try #require(image.representation(using: .png, properties: [:]))
            try png.write(to: directory.appending(path: name + ".png"), options: .atomic)
        }
    }

    private func settle(_ windows: Surface...) async throws {
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(50))
            for surface in windows { surface.host.layoutSubtreeIfNeeded() }
        }
    }

    private func settings(_ pane: SettingsPane, in workspace: Workspace) -> SettingsOverlay {
        let lease = WorkspaceRouteLease(workspace: workspace.currentWorkspaceID, device: workspace.deviceID,
                                        reset: workspace.workspaceResetRevision, connection: workspace.connectionRevision)
        return SettingsOverlay(workspace: workspace, updates: DesktopUpdates(), pane: .constant(pane),
                               lease: lease, screen: CGSize(width: 1440, height: 900),
                               localModels: LocalModelLibrary(), setupDeparture: .constant(nil)) { _ in
            Issue.record("Appearance change dismissed settings")
        }
    }

    private func center() async throws -> CenterModel {
        let workspace = Workspace(preview: true)
        let device = UUID(), id = UUID()
        workspace.deviceID = device
        let packages = ["Calendar", "Notes", "Tasks"].map { name in
            ComponentJSON.object([
                "id": .string(UUID().uuidString), "memberAreas": .array([]), "official": .bool(true),
                "manifest": .object(["id": .string(name.lowercased()), "name": .string(name),
                                     "version": .string("1.0.0")])
            ])
        }
        let client = ComponentClient(area: nil) { request in
            var fields: ComponentClient.Payload = [
                "revision": .number(1), "workspaceID": .string(id.uuidString),
                "deviceID": .string(device.uuidString), "backgroundUpdates": .bool(true)
            ]
            switch request["action"]?.stringValue {
            case "catalog":
                fields["memberships"] = .bool(true)
                fields["installations"] = .array(packages)
            case "index":
                fields["entries"] = .array([])
                fields["registryVersion"] = .number(2)
                fields["catalogRevision"] = .number(1)
                fields["cached"] = .bool(false)
            case "updates":
                try #require(request["cachedOnly"] == .bool(true))
                fields["updates"] = .array([])
            case "revision": break
            default:
                Issue.record("Unexpected operation during appearance check")
                throw ServerError.invalidResponse
            }
            return .object(fields)
        }
        let model = CenterModel(workspace: workspace, client: client)
        await model.load()
        try #require(model.installed.count == 3 && model.catalog != nil)
        model.navigate(.installed)
        return model
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_APPEARANCE_EVIDENCE"] != nil))
    func settingsCenterAndWorkspaceInIsolatedWindows() async throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_APPEARANCE_EVIDENCE"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let app = NSApplication.shared
        let previous = app.appearance
        defer { app.appearance = previous }
        let suite = "appearance-matrix-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: defaults)
        // AppKit may evaluate a lazy SwiftUI row outside the task-local scope.
        let process = UserDefaults.standard
        let domain = UserDefaults.argumentDomain
        let original = process.volatileDomain(forName: domain)
        defer { process.setVolatileDomain(original, forName: domain) }
        func choose(_ language: AppLanguage) {
            var args = original
            args["aides.language"] = language.rawValue
            process.setVolatileDomain(args, forName: domain)
            local.language = language
        }

        try await DesktopLocalization.$shared.withValue(local) {
            choose(.english)
            let workspace = CanvasExamples.makeWorkspace()
            try #require(workspace.isPreview)
            // Keep the real chat settings row visible without scrolling past
            // the optional preview cloud accounts.
            workspace.state.cloudConnections = []
            workspace.state.models.removeAll { $0.connectionID != nil }
            workspace.state.settings.defaultModelID = nil
            let size = CGSize(width: 1184, height: 804)
            let model = try await center()
            let components = WorkspaceComponents(workspace: model.workspace, review: .constant(nil),
                                                 client: model.client, model: model)
            let center = Surface(components, size: .init(width: 1160, height: 780), defaults: defaults)
            let appearance = Surface(settings(.appearance, in: workspace), size: size, defaults: defaults)
            defer { appearance.window.close(); center.window.close() }
            try await settle(appearance, center)

            let picker = try appearance.control(DesktopPickerTrigger.self, id: "settings-theme")
            let search = try center.control(NSTextField.self, id: "component-center-search")
            try #require(appearance.window.makeFirstResponder(picker))
            try #require(center.window.makeFirstResponder(search))
            let editor = try #require(search.currentEditor() as? NSTextView)
            editor.insertText("Notes", replacementRange: NSRange(location: NSNotFound, length: 0))
            let selection = NSRange(location: 1, length: 2)
            editor.setSelectedRange(selection)
            try await settle(appearance, center)
            try #require(model.page == .search("Notes"))
            let visit = model.navigationID
            for theme in DesktopTheme.allCases {
                defaults.set(theme.rawValue, forKey: DesktopTheme.preferenceKey)
                for (mode, systemDark) in [(DesktopAppearance.system, false), (.system, true), (.light, true), (.dark, false)] {
                    app.appearance = NSAppearance(named: systemDark ? .darkAqua : .aqua)
                    defaults.set(mode.rawValue, forKey: "aides.appearance")
                    let dark = mode == .system ? systemDark : mode == .dark
                    try await settle(appearance, center)
                    for surface in [appearance, center] {
                        #expect(surface.reading.palette?.theme == theme)
                        #expect(surface.reading.palette?.dark == dark)
                        #expect(surface.reading.fonts == DesktopTypography())
                    }
                    #expect(appearance.window.firstResponder === picker)
                    #expect(picker.accessibilityRole() == .popUpButton)
                    #expect(picker.accessibilityValue() as? String == theme.title(in: .english))
                    #expect(search.currentEditor() === editor && editor.selectedRange() == selection)
                    #expect(model.navigationID == visit && model.page == .search("Notes"))
                    if mode == .system && theme == .sunlitIsle {
                        try appearance.save("appearance-en-system-" + (dark ? "dark" : "light"), in: directory)
                    }
                }
            }

            defaults.set("light", forKey: "aides.appearance")
            let models = Surface(settings(.models, in: workspace), size: size, defaults: defaults)
            defer { models.window.close() }
            try await settle(models, appearance, center)
            let localModel = try models.control(DesktopPickerTrigger.self, id: "chat-settings-default-model")
            #expect(localModel.accessibilityValue() as? String == "Choose a local model")
            #expect(!localModel.visibleRect.isEmpty)
            try models.save("models-en-study", in: directory)
            try await chatWindow(workspace, width: 1184, name: "workspace-en-study", in: directory, defaults: defaults)

            choose(.simplifiedChinese)
            defaults.set(DesktopTheme.blueprint.rawValue, forKey: DesktopTheme.preferenceKey)
            defaults.set("system", forKey: "aides.appearance")
            app.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
            try await settle(appearance, center)
            #expect(model.navigationID == visit && model.page == .search("Notes"))
            #expect(search.currentEditor() === editor && editor.selectedRange() == selection)
            #expect(picker.accessibilityValue() as? String == "蓝图")
            #expect(appearance.window.firstResponder === picker)
            #expect(appearance.reading.palette?.dark == true)
            print("AppKit high contrast dark, SwiftUI increased = \(appearance.reading.palette?.increased == true)")
            defaults.set(20, forKey: DesktopTypography.uiKey)
            defaults.set(26, forKey: DesktopTypography.codeKey)
            defaults.set(28, forKey: DesktopTypography.contentKey)
            let narrow = Surface(settings(.appearance, in: workspace), size: .init(width: 430, height: 704), defaults: defaults)
            defer { narrow.window.close() }
            try await settle(narrow, appearance, center, models)
            for surface in [narrow, appearance, center, models] {
                #expect(surface.reading.fonts == DesktopTypography(ui: 20, code: 26, content: 28))
                #expect(surface.reading.palette?.theme == .blueprint)
            }
            let narrowTheme = try narrow.control(DesktopPickerTrigger.self, id: "settings-theme")
            #expect(narrowTheme.accessibilityValue() as? String == "蓝图")
            // NSViewRepresentable can have a fractional point size. Compare
            // the clip against the painted area at backing-pixel precision.
            let painted = narrowTheme.convertToBacking(narrowTheme.bounds)
            let visible = narrowTheme.convertToBacking(narrowTheme.visibleRect)
            let frame = narrowTheme.convert(narrowTheme.bounds, to: narrow.host)
            print("Narrow theme frame (pt) \(frame), bounds (px) \(painted), visible (px) \(visible)")
            #expect(frame.width > 0 && frame.height > 0)
            #expect(narrow.host.bounds.contains(frame))
            #expect(visible.contains(painted.insetBy(dx: 1, dy: 1)))
            #expect(search.accessibilityLabel() == "搜索组件")
            #expect(search.currentEditor() === editor && editor.selectedRange() == selection)
            #expect(editor.font?.pointSize == DesktopTypography(ui: 20).pointSize(for: .sidebar))
            #expect(editor.textColor?.usingColorSpace(.sRGB) == search.textColor?.usingColorSpace(.sRGB))
            model.back()
            #expect(model.page == .installed)
            try await settle(center)
            try narrow.save("appearance-zh-blueprint-narrow", in: directory)
            try center.save("components-zh-blueprint", in: directory)
            try await chatWindow(workspace, width: 820, name: "workspace-zh-blueprint", in: directory, defaults: defaults)
        }
    }

    private func chatWindow(_ workspace: Workspace, width: CGFloat, name: String,
                            in directory: URL, defaults: UserDefaults) async throws {
        let chat = WorkspaceView(canvasWorkspace: workspace, updates: DesktopUpdates(), location: .home,
                                 page: .chat(CanvasExamples.homeChat.id), settings: nil, search: false)
        let surface = Surface(chat, size: .init(width: width, height: width > 820 ? 804 : 550), defaults: defaults)
        defer { surface.window.close() }
        try await settle(surface)
        try surface.save(name, in: directory)
    }
}
#endif
