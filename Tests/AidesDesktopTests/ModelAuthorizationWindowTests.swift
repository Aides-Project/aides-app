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

extension ModelAuthorizationWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MODEL_AUTH_WINDOWS"] != nil))
    func responsiveModelSteps() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_MODEL_AUTH_WINDOWS"])
        let output = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let name = "model-step-window-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        let settings = DesktopLocalization(preferences: prefs)
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Fixture", role: .task)
        workspace.state.chats = [chat]
        workspace.previewConnection(WorkspaceConnection(mode: .remote("https://studio.example.invalid")))
        let session = try #require(ChatSession(workspace))
        let before = workspace.state.cloudConnections
        try await DesktopLocalization.$shared.withValue(settings) {
            for (language, size, font) in [(AppLanguage.english, CGSize(width: 820, height: 522), 13),
                                            (.simplifiedChinese, CGSize(width: 320, height: 300), 20)] {
                settings.language = language
                let dark = language == .simplifiedChinese
                let type = DesktopTypography(ui: font)
                let views: [(String, AnyView)] = [
                    ("catalog", AnyView(LocalModelCatalogModal(workspace: workspace, library: LocalModelLibrary()) {})),
                    ("connect", AnyView(CloudProviderModal(workspace: workspace, dialog: .add) {})),
                    ("chooser", AnyView(ChatModelPicker(workspace: workspace, session: session, chat: chat,
                        composition: nil) { _ in Issue.record("Unrequested model management") }))
                ]
                for (step, content) in views {
                    let root = content.frame(width: size.width, height: size.height)
                        .defaultAppStorage(prefs)
                        .buttonStyle(.desktopFlat)
                        .desktopColors()
                        .background(dark ? Color(white: 0.12) : Color.white)
                        .font(type.uiFont(.body))
                        .environment(\.desktopTypography, type)
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .environment(\.locale, Locale(identifier: language.rawValue))
                    let view = NSHostingView(rootView: root)
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                          styleMask: .titled, backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    // The static chooser needs no server read. Capture its first layout
                    // in this test task, before AppKit's independent focus callback.
                    if step != "chooser" { try await Task.sleep(for: .milliseconds(130)) }
                    view.layoutSubtreeIfNeeded()
                    #expect(!window.isVisible && view.bounds.size == size)
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let png = try #require(image.representation(using: .png, properties: [:]))
                    try png.write(to: output.appending(path: language.rawValue + "-" + step + ".png"))
                }
            }
        }
        #expect(workspace.state.cloudConnections == before)
        #expect(workspace.state.chats.first?.modelID == nil)
    }
}
#endif
