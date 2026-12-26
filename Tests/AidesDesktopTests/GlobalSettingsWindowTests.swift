#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct GlobalSettingsWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SETTINGS_EVIDENCE"] != nil))
    func renderFivePagesInIndependentHiddenWindows() async throws {
        let output = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_SETTINGS_EVIDENCE"]))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "settings-window-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: prefs)
        let workspace = Workspace(preview: true)
        try #require(workspace.isPreview)
        var archived = Chat(title: "Design review · 设计评审", role: .task)
        archived.archivedAt = Date(timeIntervalSince1970: 1_798_632_000)
        workspace.state.chats = [archived]
        workspace.state.metrics.requests = 24
        workspace.state.metrics.inputTokens = 8613
        workspace.state.metrics.outputTokens = 0
        let lease = WorkspaceRouteLease(workspace: workspace.currentWorkspaceID, device: workspace.deviceID,
                                        reset: workspace.workspaceResetRevision, connection: workspace.connectionRevision)
        try await DesktopLocalization.$shared.withValue(localization) {
            for (language, dark, width, height, ui, code, content) in [
                (AppLanguage.english, false, 1184, 804, 13, 13, 16),
                (.simplifiedChinese, true, 820, 522, 20, 26, 28),
                (.english, true, 574, 522, 20, 10, 11),
                (.english, false, 594, 522, 13, 13, 16),
                (.english, false, 595, 522, 13, 13, 16),
                (.simplifiedChinese, true, 674, 522, 20, 10, 11),
                (.simplifiedChinese, false, 344, 324, 13, 13, 16),
                (.english, false, 344, 324, 20, 26, 28)
            ] {
                localization.language = language
                prefs.set(ui, forKey: DesktopTypography.uiKey)
                prefs.set(code, forKey: DesktopTypography.codeKey)
                prefs.set(content, forKey: DesktopTypography.contentKey)
                let type = DesktopTypography(ui: ui, code: code, content: content)
                let size = CGSize(width: width, height: height)
                for page in [SettingsPane.general, .appearance, .usage, .archivedChats, .application] {
                    let root = SettingsOverlay(workspace: workspace, updates: DesktopUpdates(), pane: .constant(page),
                                               lease: lease, screen: CGSize(width: 1280, height: 900),
                                               localModels: LocalModelLibrary(), setupDeparture: .constant(nil)) { _ in
                        Issue.record("Settings must not close while rendering")
                    }
                    .frame(width: size.width, height: size.height)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .defaultAppStorage(prefs)
                    .buttonStyle(.desktopFlat)
                    .desktopColors()
                    .font(type.uiFont(.body))
                    .environment(\.desktopTypography, type)
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .environment(\.locale, L10n.locale)
                    let view = NSHostingView(rootView: root)
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                          styleMask: .titled, backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(150))
                    view.layoutSubtreeIfNeeded()
                    #expect(!window.isVisible)
                    #expect(view.bounds.size == size)
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let png = try #require(image.representation(using: .png, properties: [:]))
                    let name = "\(page.rawValue)-\(language.rawValue)-\(width).png"
                    try png.write(to: output.appending(path: name))
                }
            }
        }
    }
}
#endif
