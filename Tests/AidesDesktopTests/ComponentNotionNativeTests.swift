#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension ComponentNotionBindingTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_NOTION_EVIDENCE"] != nil))
    func nativeNotionControls() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_NOTION_EVIDENCE"]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "aides.notion." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: prefs)
        let preview = Workspace(preview: true)
        let client = ComponentClient(area: UUID()) { _ in
            Issue.record("Opening the Notion editor must not initiate a request.")
            throw ServerError.invalidResponse
        }
        let choice = ComponentJSON.object(["id": .string("notion"), "origin": .string(NotionConnection.origin)])
        let service = ComponentJSON.object(["connections": .array([choice]), "operations": .array(operations)])
        let package = ComponentJSON.object(["id": .string("I"), "manifest": .object(["id": .string("demo"),
            "name": .string("Notion"), "version": .string("1.0.0")]), "connectors": .object(["notion": service])])
        try await DesktopLocalization.$shared.withValue(local) {
            for dark in [false, true] {
                local.language = dark ? .simplifiedChinese : .english
                let type = DesktopTypography(ui: dark ? 18 : 14)
                let theme: DesktopTheme = dark ? .study : .blueprint
                let palette = theme.palette(dark: dark)
                @MainActor func shot(_ name: String, _ body: some View, width: CGFloat = 540, height: CGFloat) async throws {
                    let size = NSRect(x: 0, y: 0, width: width, height: height)
                    let root = body.frame(width: width, height: height).background(palette.surface.color)
                        .foregroundStyle(palette.text.color, palette.secondary.color)
                        .environment(\.desktopTypography, type)
                        .environment(\.desktopAccent, DesktopAccent(theme: theme))
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .font(type.uiFont(.body))
                    let window = NSWindow(contentRect: size, styleMask: [.titled, .closable], backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    let view = NSHostingView(rootView: root)
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(200))
                    view.layoutSubtreeIfNeeded()
                    if name == "page" || name == "source" {
                        @MainActor func descendants(_ parent: NSView) -> [NSView] {
                            parent.subviews.flatMap { [$0] + descendants($0) }
                        }
                        let views = descendants(view)
                        let picker = try #require(views.compactMap { $0 as? DesktopPickerTrigger }.first)
                        #expect(picker.accessibilityRole() == .popUpButton)
                        #expect(!views.compactMap { $0 as? NSTextField }.contains { $0.isEditable })
                    }
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let data = try #require(image.representation(using: .png, properties: [:]))
                    try data.write(to: folder.appending(path: name + (dark ? "-zh-dark.png" : "-en-light.png")))
                }
                let draft = ComponentAccountDraft(name: "Studio", declaration: "notion", subject: workspace, scopeText: "content.read")
                try await shot("connect", ComponentAccountEditor(preview: preview, client: client, item: package,
                    entry: choice, draft: draft, profiles: []), height: 605)
                try await shot("replace", ComponentAccountEditor(workspace: preview, client: client, revision: 1, item: package,
                    entry: choice, replacing: account(NotionConnection.permissions)), height: 555)
                let permissions = Form {
                    ComponentNotionAccount(replacing: nil, draft: .constant(draft), secret: .constant(""))
                }.formStyle(.desktopSettings)
                try await shot("permissions", permissions, width: 500, height: dark ? 800 : 675)
                for (name, selector) in [("page",page), ("source",source)] {
                    let form = Form {
                        Section {
                            ComponentNotionResources(draft: .constant(binding(selector))).id("grant")
                        } header: { DesktopSectionHeader(L10n.text("Resources")) }
                    }.formStyle(.desktopSettings)
                    try await shot(name, form, width: dark ? 450 : 504, height: dark ? 630 : 520)
                }
            }
        }
    }
}
#endif
