#if DEBUG
import AidesCore
import AppKit
import ApplicationServices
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
                    // Include AppKit's deferred first-responder and geometry changes.
                    try await Task.sleep(for: .milliseconds(150))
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

    /// Construct the picker with one observable language, then lay it out
    /// under a different task-local value to expose deferred lookups.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MODEL_AUTH_WINDOWS"] != nil))
    func nativeChooserAXTitles() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_MODEL_AUTH_WINDOWS"])
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "model-ax-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        let other = try #require(UserDefaults(suiteName: suite + "-other"))
        defer {
            prefs.removePersistentDomain(forName: suite)
            other.removePersistentDomain(forName: suite + "-other")
        }
        let selected = DesktopLocalization(preferences: prefs)
        let ambient = DesktopLocalization(preferences: other)
        let workspace = Workspace(preview: true)
        workspace.previewConnection(WorkspaceConnection(mode: .remote("https://studio.example.invalid")))
        let chat = Chat(title: "Fixture", role: .task)
        workspace.state.chats = [chat]
        let session = try #require(ChatSession(workspace))
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        var evidence = [String]()
        try await DesktopLocalization.$shared.withValue(ambient) {
            for narrow in [false, true] {
                let size = NSSize(width: narrow ? 320 : 820, height: narrow ? 300 : 522)
                let type = DesktopTypography(ui: narrow ? 20 : 13)
                selected.language = narrow ? .simplifiedChinese : .english
                ambient.language = narrow ? .english : .simplifiedChinese
                let picker = DesktopLocalization.$shared.withValue(selected) {
                    ChatModelPicker(workspace: workspace, session: session, chat: chat, composition: nil) { _ in
                        Issue.record("Model management opened unexpectedly")
                    }
                }
                let root = picker.frame(width: size.width, height: size.height)
                    .defaultAppStorage(prefs)
                    .desktopColors()
                    .environment(\.desktopTypography, type)
                    .environment(\.colorScheme, narrow ? .dark : .light)
                    .desktopUIFont(.body)
                    .buttonStyle(.desktopFlat)
                let host = NSHostingView(rootView: root)
                let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                                    styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.appearance = NSAppearance(named: narrow ? .darkAqua : .aqua)
                panel.isReleasedWhenClosed = false
                panel.ignoresMouseEvents = true
                panel.alphaValue = 0
                panel.contentView = host
                panel.orderBack(nil)
                defer { panel.close() }
                for pass in 0...1 {
                    if pass == 1 {
                        selected.language = narrow ? .english : .simplifiedChinese
                        ambient.language = narrow ? .simplifiedChinese : .english
                    }
                    let zh = selected.language == .simplifiedChinese
                    var expected = ["chat-model-manage": zh ? "管理模型…" : "Manage models…",
                                    "chat-model-cancel": zh ? "取消" : "Cancel"]
                    if narrow { expected["chat-model-series"] = zh ? "模型系列" : "Model series" }
                    var actual = [String: [String]]()
                    let end = ContinuousClock.now + .seconds(2)
                    repeat {
                        try await Task.sleep(for: .milliseconds(150))
                        host.layoutSubtreeIfNeeded()
                        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                        _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 20, y: 20)))
                        var nodes: [AnyObject] = [host]
                        var seen = Set<ObjectIdentifier>()
                        actual.removeAll()
                        while let node = nodes.popLast(), seen.count < 800 {
                            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                            if let key = node.accessibilityIdentifier?(), expected[key] != nil,
                               node.accessibilityRole?() == .button {
                                actual[key] = [node.accessibilityLabel?(), node.accessibilityTitle?()].compactMap { $0 }
                            }
                            nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                        }
                    } while !expected.allSatisfy({ actual[$0.key]?.contains($0.value) == true }) && ContinuousClock.now < end
                    for key in expected.keys.sorted() {
                        let labels = actual[key] ?? []
                        evidence.append("\(Int(size.width)) \(pass) \(selected.language.rawValue) \(key) \(labels)")
                        #expect(labels.contains(expected[key] ?? ""), "Missing or incorrect AX title for \(key)")
                    }
                }
            }
        }
        try evidence.joined(separator: "\n").write(to: output.appending(path: "chooser-ax.txt"), atomically: true,
                                                 encoding: .utf8)
    }
}
#endif
