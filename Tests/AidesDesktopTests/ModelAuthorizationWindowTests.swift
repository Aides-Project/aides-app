#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ModelAuthorizationWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MODEL_AUTH_WINDOWS"] != nil))
    func pairedModelForms() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_MODEL_AUTH_WINDOWS"])
        let output = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let name = "model-auth-window-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        let settings = DesktopLocalization(preferences: prefs)
        let workspace = Workspace(preview: true)
        workspace.previewConnection(WorkspaceConnection(mode: .remote("https://studio.example.test")))
        try await DesktopLocalization.$shared.withValue(settings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                settings.language = language
                let dark = language == .simplifiedChinese
                let type = DesktopTypography(ui: dark ? 20 : 14)
                for method in [CloudConnectionMethod.chatGPTSubscription, .openAIKey] {
                    let connection = try #require(workspace.state.cloudConnections?.first { $0.method == method })
                    let form = CloudProviderModal(workspace: workspace, dialog: .replace(connection)) {
                        Issue.record("The form closed unexpectedly")
                    }
                    let root = form.frame(width: dark ? 440 : 680, height: 580)
                        .background(dark ? Color(white: 0.12) : Color.white)
                        .font(type.uiFont(.body))
                        .environment(\.desktopTypography, type)
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .environment(\.locale, Locale(identifier: language.rawValue))
                    let view = NSHostingView(rootView: root)
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                          styleMask: .titled, backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(100))
                    view.layoutSubtreeIfNeeded()
                    #expect(!window.isVisible && view.bounds.height == 580)
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let png = try #require(image.representation(using: .png, properties: [:]))
                    try png.write(to: output.appending(path: language.rawValue + "-" + method.rawValue + ".png"))
                }
            }
        }
    }
}
#endif
