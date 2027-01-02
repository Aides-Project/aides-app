#if DEBUG
import AidesCore
import AppKit
import Darwin
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run alone in an empty home. Observe the real WorkspaceView changing its
/// own route on receipt of the in-memory response. No scripted page switches.
@MainActor
struct AideFlowWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AIDE_FLOW_WINDOWS"] != nil))
    func setupToGreetingAndBackToOrdinaryDraft() async throws {
        let env = ProcessInfo.processInfo.environment
        let output = try #require(env["AIDES_AIDE_FLOW_WINDOWS"])
        let home = try #require(env["HOME"])
        try #require(output.hasPrefix("/") && !FileManager.default.fileExists(atPath: output))
        try #require(home.hasPrefix("/private/tmp/aides-language-windows-home."))
        try #require(!CloudPreviewData.isPreview && env["CFFIXED_USER_HOME"] == home)
        try #require((home as NSString).deletingLastPathComponent == "/private/tmp")
        let actual = try #require(realpath(NSHomeDirectory(), nil))
        defer { free(actual) }
        try #require(String(cString: actual) == home)
        let domain = try #require(DesktopLocalization.isolatedWindowDomain)
        let isolated = try #require(DesktopLocalization.isolatedWindowPreferences)
        try #require(isolated.object(forKey: "aides.language") == nil)
        defer { isolated.removePersistentDomain(forName: domain) }
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        for (tag, reduced) in [("en", false), ("ar", false), ("zh-Hans", false), ("en", true)] {
            let language = try #require(AppLanguage(rawValue: tag))
            DesktopLocalization.shared.language = language
            let folder = directory.appending(path: reduced ? tag + "-reduced" : tag)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let session = AideWindowTransport.session()
            defer { session.invalidateAndCancel() }
            let peer = try AideFlowPeer(workspace: AideWindowTransport.peer(session))
            AideWindowTransport.screen = peer
            defer { AideWindowTransport.screen = nil }
            try await exercise(peer, language: language, folder: folder, reduceMotion: reduced)
        }
    }

    @MainActor private final class Motion {
        var actual: Bool?
    }

    private struct MotionProbe: NSViewRepresentable {
        let sample: Motion
        func makeNSView(context: Context) -> NSView { NSView() }
        func updateNSView(_ view: NSView, context: Context) {
            sample.actual = context.environment.accessibilityReduceMotion
        }
    }

    private func exercise(_ peer: AideFlowPeer, language: AppLanguage, folder: URL, reduceMotion: Bool) async throws {
        let rtl = language.layoutDirection == .rightToLeft
        let size = CGSize(width: rtl ? 820 : 1120, height: 720)
        let suite = "Aides.Flow." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(rtl ? "dark" : "light", forKey: "aides.appearance")
        preferences.set(rtl ? 20 : 13, forKey: DesktopTypography.uiKey)
        let panel = AideWindowPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0
        defer { panel.makeFirstResponder(nil); panel.close() }
        let workspace = peer.workspace
        let motion = Motion()
        let reduced = reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        func mount(page: WorkspacePage?) {
            let view = WorkspaceView(canvasWorkspace: workspace, updates: DesktopUpdates(), location: .home,
                                     page: page, settings: nil, search: false)
            // The public getter is read-only. Use SwiftUI's environment
            // override for the extra test window, never a system preference.
            let root = view.frame(width: size.width, height: size.height)
                .background(MotionProbe(sample: motion))
                .environment(\.appearsActive, true).desktopWindowStyle().defaultAppStorage(preferences)
            if reduceMotion {
                panel.contentView = NSHostingView(rootView: root.environment(\._accessibilityReduceMotion, true))
            } else {
                panel.contentView = NSHostingView(rootView: root)
            }
        }
        func views<T: NSView>(_ type: T.Type, in root: NSView?) -> [T] {
            guard let root else { return [] }
            if let item = root as? T, !item.visibleRect.isEmpty { return [item] }
            return root.subviews.flatMap { views(type, in: $0) }
        }
        func editor() -> ComposerTextView? { views(ComposerTextView.self, in: panel.contentView).first }
        func greetings() -> [String] { views(SelectionTextView.self, in: panel.contentView).map(\.string) }
        func nodes(_ id: String) -> [AnyObject] {
            guard let host = panel.contentView else { return [] }
            var windows: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 20, y: 20)))
            var result = [AnyObject]()
            _ = FollowUpInteractionTests().element(in: host) { node in
                if node.accessibilityIdentifier?() == id { result.append(node) }
                return false
            }
            return result
        }
        func label(_ node: AnyObject) -> String {
            if let text = node.accessibilityLabel?(), !text.isEmpty { return text }
            if let text = node.accessibilityTitle?(), !text.isEmpty { return text }
            if node.accessibilityRole?() == .staticText, let text: String = node.accessibilityValue?() { return text }
            return ""
        }
        func press(_ id: String) throws {
            let matches = nodes(id)
            try #require(matches.count == 1, "\(id) count \(matches.count)")
            let button = matches[0]
            try #require(button.isAccessibilityEnabled?() == true && button.accessibilityPerformPress?() == true, "\(id)")
        }
        func wait(_ ready: () -> Bool, at location: Testing.SourceLocation = #_sourceLocation) async throws {
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(45))
                panel.contentView?.layoutSubtreeIfNeeded()
                if ready() { return }
            }
            panel.diagnose(location) { !nodes($0).isEmpty }
            try? capture("timeout-\(location.line)")
            try #require(ready(), "\(folder.lastPathComponent), POSTs \(peer.requests.count)", sourceLocation: location)
        }
        func capture(_ stage: String) throws {
            try #require(panel.alphaValue == 0 && panel.ignoresMouseEvents && panel.attachedSheet == nil)
            let host = try #require(panel.contentView)
            host.layoutSubtreeIfNeeded()
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let png = try #require(image.representation(using: .png, properties: [:]))
            try png.write(to: folder.appending(path: stage + ".png"), options: .withoutOverwriting)
        }
        func heading(_ text: String) throws -> CGPoint {
            let titles = nodes("workspace-page-title")
            try #require(titles.count == 1)
            try #require(label(titles[0]) == text)
            let frame = panel.convertFromScreen(try #require(titles[0].accessibilityFrame?()))
            let edge = DesktopLocalization.shared.language.layoutDirection == .rightToLeft ? frame.maxX : frame.minX
            #expect(abs(size.height - frame.midY - 25) < 3)
            return CGPoint(x: edge, y: frame.midY)
        }
        func transition(_ button: String, _ stage: String) async throws {
            try press(button)
            let start = ProcessInfo.processInfo.systemUptime
            // Sample the same offset on all transitions. Transparent panels
            // need not have a running presentation tree. Record observations
            // separately from settled-frame and navigation assertions.
            try await Task.sleep(for: .milliseconds(85))
            panel.contentView?.layoutSubtreeIfNeeded()
            let milliseconds = Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            try capture(stage + "-sample")
            print("Aide \(folder.lastPathComponent) \(stage) sample \(milliseconds) ms, motion reduced \(reduced), titles \(nodes("workspace-page-title").map(label))")
            try await Task.sleep(for: .milliseconds(290))
        }
        func typeDraft(_ draft: String) async throws {
            let input = try #require(editor())
            try #require(input.string.isEmpty && panel.makeFirstResponder(input))
            input.insertText(draft, replacementRange: .init(location: 0, length: 0))
            try await wait { editor()?.string == draft }
        }

        mount(page: .compose(.home))
        panel.orderBack(nil)
        try await wait { editor() != nil && !nodes("home-aide").isEmpty && motion.actual == reduced }
        let draft = "North 09:30 / 普通草稿"
        try await typeDraft(draft)
        try await wait { !nodes("home-agent-resume-chat").isEmpty }
        let selection = NSRange(location: 2, length: 6)
        do {
            let ordinary = try #require(editor())
            ordinary.setSelectedRange(selection)
        }
        try await wait { editor()?.selectedRange() == selection }
        func resumeDraft(_ stage: String) async throws {
            try press("home-agent-resume-chat")
            try await wait { editor()?.string == draft && greetings().isEmpty && nodes("aide-setup-header").isEmpty }
            try await Task.sleep(for: .milliseconds(250))
            let restored = try #require(editor())
            print("Aide \(stage) draft selection \(NSStringFromRange(restored.selectedRange())), POSTs \(peer.requests.count)")
            try capture(stage)
            try #require(restored.string == draft && restored.selectedRange() == selection)
        }
        try capture("ordinary")
        try press("home-aide")
        let row = try #require(ChatModelCatalog(workspace.state).rows.first)
        let model = "chat-model-" + row.id.uuidString
        try await wait { !nodes(model).isEmpty && editor() == nil }
        // Return from the unconfigured route before any Aide chat exists,
        // then check the same selection again across actual creation below.
        try await resumeDraft("ordinary-after-picker")
        try #require(peer.requests.isEmpty && workspace.state.chats.isEmpty)
        try press("home-aide")
        try await wait { !nodes(model).isEmpty && editor() == nil }
        let origin = try heading("Aide")
        func samePosition(_ title: String) throws {
            let current = try heading(title)
            #expect(abs(current.y - origin.y) < 2 && abs(current.x - origin.x) < 2)
        }
        try capture("choose")
        try press(model)
        try await wait { nodes("aide-setup-next").first?.isAccessibilityEnabled?() == true }
        try await transition("aide-setup-next", "forward")
        try await wait { (panel.firstResponder as? NSTextView)?.string == "Aide" }
        try samePosition("Aide")
        let name = rtl ? "ليلى [Atlas]*" : "小安 [Sky]*"
        let input = try #require(panel.firstResponder as? NSTextView)
        input.insertText(name, replacementRange: .init(location: 0, length: 4))
        try await wait { input.string == name }
        try capture("name")
        try await transition("aide-setup-back", "back")
        try await wait { nodes(model).first?.isAccessibilitySelected?() == true }
        try samePosition("Aide")
        try capture("selected")
        try press("aide-setup-next")
        try await wait { (panel.firstResponder as? NSTextView)?.string == name }
        try await Task.sleep(for: .milliseconds(270))
        try #require(peer.requests.isEmpty && workspace.state.chats.isEmpty)
        try samePosition("Aide")
        try capture("name-again")
        try await transition("aide-setup-next", "finish")
        try await wait { workspace.state.aideChat != nil && editor() != nil && nodes("aide-setup-header").isEmpty }
        let created = try #require(workspace.state.aideChat)
        let request = AideSetup(workspaceID: try #require(workspace.currentWorkspaceID), expectedRoute: row.route,
                                name: name, language: language.rawValue)
        let opening = try #require(created.messages.first)
        #expect(created.title == name && created.modelID == row.id && opening.role == .assistant)
        #expect(created.messages.count == 1 && opening.text.contains(name))
        if language == .english { #expect(opening.text == "Hi, I’m \(name), your personal agent!") }
        func checkChat(_ stage: String, expected: String) async throws {
            try await wait { greetings() == [opening.text] && editor()?.string == expected }
            try await Task.sleep(for: .milliseconds(250))
            let pin = try #require(nodes("home-aide").first)
            try #require(pin.isAccessibilitySelected?() == true && label(pin) == name)
            #expect(nodes("chat-welcome").isEmpty && nodes("aide-setup-next").isEmpty)
            #expect(workspace.state.aideChat?.messages.map(\.id) == [opening.id])
            #expect(peer.requests == [request] && workspace.state.tasks.isEmpty)
            try capture(stage)
        }
        try await checkChat("chat", expected: "")
        try samePosition(name)
        let separate = "Aide 10:30 / 仅草稿"
        try await typeDraft(separate)
        try await resumeDraft("ordinary-again")
        try #require(peer.requests == [request])
        try press("home-aide")
        try await checkChat("chat-again", expected: separate)
        try samePosition(name)

        // Recreate the shell on the already-saved state in another UI
        // language. The window-local drafts go away, the greeting does not.
        panel.makeFirstResponder(nil)
        DesktopLocalization.shared.language = rtl ? .english : .simplifiedChinese
        mount(page: nil)
        try await checkChat("reopened", expected: "")
        _ = try heading(name)
        #expect(workspace.state.chats.count == 1 && motion.actual == reduced)
    }
}

@MainActor
private final class AideFlowPeer: AideWindowReceiving {
    let workspace: Workspace
    var requests = [AideSetup]()

    init(workspace: Workspace) throws {
        self.workspace = workspace
        let connection = CloudPreviewData.save(.openAIKey, to: &workspace.state)
        let enabled = workspace.state.enableCloudConnection(connection)
        try #require(enabled)
    }

    func receive(_ setup: AideSetup) throws -> Data {
        requests.append(setup)
        try #require(setup.workspaceID == workspace.currentWorkspaceID && setup.expectedRoute.available(in: workspace.state))
        let template = try #require(AppLanguage.catalog.text("aide.greeting", tag: setup.language))
        let greeting = template.replacingOccurrences(of: "[[1]]", with: setup.name)
        var response = workspace.state
        try #require(response.chats.isEmpty)
        response.chats = [.aide(name: setup.name, modelID: setup.expectedRoute.modelID, greeting: greeting)]
        response.revision += 1
        return try AppJSON.encoder().encode(response)
    }
}
#endif
