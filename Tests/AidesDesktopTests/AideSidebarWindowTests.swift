#if DEBUG
import AidesCore
import AppKit
import Darwin
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run alone in the language-window sandbox. AppKit events go only to an
/// invisible panel, and FollowWindowPeer intercepts requests without a socket.
@MainActor
struct AideSidebarWindowTests {
    private final class Panel: NSPanel {
        override var isKeyWindow: Bool { true }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AIDE_SIDEBAR_WINDOWS"] != nil))
    func pinnedChatAndOrdinaryDraftHaveIndependentDestinations() async throws {
        let env = ProcessInfo.processInfo.environment
        let home = try #require(env["HOME"])
        try #require(home.hasPrefix("/private/tmp/aides-language-windows-home.") &&
                     (home as NSString).deletingLastPathComponent == "/private/tmp" && env["CFFIXED_USER_HOME"] == home)
        let actual = try #require(realpath(NSHomeDirectory(), nil))
        defer { free(actual) }
        try #require(String(cString: actual) == home)
        let output = try #require(env["AIDES_AIDE_SIDEBAR_WINDOWS"])
        try #require(output.hasPrefix("/") && !FileManager.default.fileExists(atPath: output))
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        let domain = try #require(DesktopLocalization.isolatedWindowDomain)
        let preferences = try #require(DesktopLocalization.isolatedWindowPreferences)
        defer { preferences.removePersistentDomain(forName: domain) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let app = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            app.finishLaunching()
        }
        for tag in ["en", "ar", "zh-Hans", "zh-Hant", "fr", "es", "ja"] {
            let language = try #require(AppLanguage(rawValue: tag))
            for dark in [false, true] {
                DesktopLocalization.shared.language = language
                preferences.set(dark ? "dark" : "light", forKey: "aides.appearance")
                preferences.set(dark ? 20 : 13, forKey: DesktopTypography.uiKey)
                preferences.set(dark ? 20 : 16, forKey: DesktopTypography.contentKey)
                try await exercise(language, dark: dark, preferences: preferences, folder: folder)
            }
        }
    }

    private func exercise(_ language: AppLanguage, dark: Bool, preferences: UserDefaults, folder: URL) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let prefix = language.rawValue + (dark ? "-narrow-dark" : "-wide-light")
        let name = dark ? "**Atlas** / 小安 / مساعد شخصي / [North](B432)" : AideSetup.defaultName
        let template = try #require(AppLanguage.catalog.text("aide.greeting", tag: language.rawValue))
        let greeting = template.replacingOccurrences(of: "[[1]]", with: name)
        try #require(greeting.contains(name))
        let aide = Chat.aide(name: name, modelID: peer.model.id, greeting: greeting)
        var ordinary = Chat(title: name, role: .task)
        ordinary.modelID = peer.model.id
        ordinary.messages = [peer.origin]
        peer.state.supportsAide = true
        peer.state.chats = [aide, ordinary]
        peer.state.tasks = []
        peer.publish()

        let draft = "Atlas 09:30 / 仅草稿"
        let view = WorkspaceView(canvasWorkspace: peer.workspace, updates: DesktopUpdates(), location: .home,
                                 page: .chat(ordinary.id), settings: nil, search: false, chatDrafts: [ordinary.id: draft])
        let size = CGSize(width: dark ? 820 : 1120, height: 730)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .environment(\.appearsActive, true).desktopWindowStyle().defaultAppStorage(preferences))
        let window = Panel(contentRect: .init(origin: .zero, size: size), styleMask: [.titled, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        window.orderBack(nil)
        defer { window.makeFirstResponder(nil); window.close() }

        func editor(in view: NSView) -> ComposerTextView? {
            if let field = view as? ComposerTextView { return field }
            for child in view.subviews { if let field = editor(in: child) { return field } }
            return nil
        }
        func messages(in view: NSView) -> [SelectionTextView] {
            if let text = view as? SelectionTextView, !text.visibleRect.isEmpty { return [text] }
            return view.subviews.flatMap { messages(in: $0) }
        }
        func nodes() -> [AnyObject] {
            var windows: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
            var result = [AnyObject]()
            _ = FollowUpInteractionTests().element(in: host) { node in result.append(node); return false }
            return result
        }
        func text(_ node: AnyObject) -> String {
            if let label = node.accessibilityLabel?(), !label.isEmpty { return label }
            if let title = node.accessibilityTitle?(), !title.isEmpty { return title }
            if node.accessibilityRole?() == .staticText, let value: String = node.accessibilityValue?() { return value }
            return ""
        }
        func wait(_ ready: () -> Bool, at site: Testing.SourceLocation = #_sourceLocation) async throws {
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(50))
                host.layoutSubtreeIfNeeded()
                if ready() { return }
            }
            print(prefix, "controls", nodes().map { [$0.accessibilityIdentifier?() ?? "-", text($0)] })
            try #require(ready(), "\(prefix) navigation", sourceLocation: site)
        }
        var observed = Set<String>()
        func single(_ id: String, in controls: [AnyObject]) throws -> AnyObject {
            let found = controls.filter { $0.accessibilityIdentifier?() == id }
            if found.count != 1, observed.insert(id).inserted {
                for item in found {
                    print(prefix, id, item.accessibilityRole?()?.rawValue ?? "-", text(item),
                          "frame", String(describing: item.accessibilityFrame?()),
                          "children", (item.accessibilityChildren?() ?? []).map {
                              ($0 as AnyObject).accessibilityRole?()?.rawValue ?? "-"
                          }, "actions", (item.accessibilityCustomActions?() ?? []).map(\.name))
                }
            }
            // Raw AppKit children can include SidebarPageFocus even with
            // accessibilityHidden(true). Check its exact leading-edge geometry
            // and lack of an action before counting the one actual control.
            if id == "home-aide" {
                let buttons = found.filter { $0.accessibilityRole?() == .button }
                try #require(buttons.count == 1, "\(prefix) \(id) buttons \(buttons.count)")
                try #require(found.count <= 2)
                let row = try #require(buttons[0].accessibilityFrame?())
                for mark in found where mark !== buttons[0] {
                    try #require(mark.accessibilityRole?()?.rawValue == "AXUnknown")
                    let rect = try #require(mark.accessibilityFrame?())
                    let rtl = DesktopLocalization.shared.language.layoutDirection == .rightToLeft
                    let inset = rtl ? row.maxX - rect.maxX : rect.minX - row.minX
                    try #require(rect.width == 3 && rect.height == 16)
                    try #require(abs(inset - 2) < 0.5 && abs(row.midY - rect.midY) <= 0.5)
                    let value: String? = mark.accessibilityValue?()
                    try #require(text(mark).isEmpty && (value ?? "").isEmpty)
                    let children = mark.accessibilityChildren?() ?? []
                    let actions = mark.accessibilityCustomActions?() ?? []
                    try #require(children.isEmpty && actions.isEmpty)
                    try #require(mark.accessibilityPerformPress?() != true)
                }
                return buttons[0]
            }
            try #require(found.count == 1, "\(prefix) \(id), found \(found.count)")
            return found[0]
        }
        func press(_ item: AnyObject) throws {
            try #require(item.isAccessibilityEnabled?() == true && item.accessibilityPerformPress?() == true)
        }
        func capture(_ phase: String) throws {
            let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: pixels)
            let png = try #require(pixels.representation(using: .png, properties: [:]))
            try png.write(to: folder.appending(path: "\(prefix)-\(phase).png"), options: .withoutOverwriting)
        }
        func row(in controls: [AnyObject], pinned: Bool) throws -> AnyObject {
            let chats = controls.filter { $0.accessibilityRole?() == .button && text($0) == name }
            try #require(chats.count == 2, "\(prefix) expected exactly two same-name buttons, found \(chats.count)")
            let pin = try single("home-aide", in: controls)
            try #require(text(pin) == name)
            let other = try #require(chats.first { $0.accessibilityIdentifier?() != "home-aide" })
            let pinnedFrame = try #require(pin.accessibilityFrame?())
            let otherFrame = try #require(other.accessibilityFrame?())
            try #require(pinnedFrame.minY > otherFrame.maxY)
            let frame = window.convertFromScreen(pinnedFrame)
            let rtl = DesktopLocalization.shared.language.layoutDirection == .rightToLeft
            try #require(rtl ? frame.midX > size.width / 2 : frame.midX < size.width / 2)
            return pinned ? pin : other
        }
        func check(_ phase: String, pinned: Bool, expected: String) async throws {
            try await wait {
                editor(in: host)?.string == expected &&
                    nodes().contains { $0.accessibilityIdentifier?() == "home-aide" }
            }
            try await Task.sleep(for: .milliseconds(380))
            host.layoutSubtreeIfNeeded()
            let controls = nodes()
            let active = try row(in: controls, pinned: pinned)
            let other = try row(in: controls, pinned: !pinned)
            try #require(active.isAccessibilitySelected?() == true && other.isAccessibilitySelected?() != true)
            let heading = try single("workspace-page-title", in: controls)
            try #require(text(heading) == name)
            let greetings = messages(in: host).filter { $0.string == greeting }
            try #require(greetings.count == (pinned ? 1 : 0), "\(prefix) \(phase) greeting \(greetings.count)")
            if let opening = greetings.first {
                let value = opening.attributedString()
                value.enumerateAttribute(.link, in: NSRange(location: 0, length: value.length)) { link, _, _ in
                    #expect(link == nil)
                }
            }
            try #require(editor(in: host)?.string == expected)
            try capture(phase)
        }

        try await check("ordinary", pinned: false, expected: draft)
        let pin = try row(in: nodes(), pinned: true)
        if ["en", "ar"].contains(language.rawValue) {
            let frame = window.convertFromScreen(try #require(pin.accessibilityFrame?()))
            func focused() -> Bool {
                guard let view = window.firstResponder as? NSView, !(view is NSTextView) else { return false }
                let rect = view.convert(view.bounds, to: nil)
                return frame.contains(CGPoint(x: rect.midX, y: rect.midY))
            }
            for _ in 0..<40 where !focused() {
                window.selectNextKeyView(nil)
                try await Task.sleep(for: .milliseconds(45))
            }
            try #require(focused(), "\(prefix) keyboard focus must reach the pin before activation")
            let key = dark ? " " : "\r"
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: dark ? 49 : 36))
            window.sendEvent(event)
        } else {
            try press(pin)
        }
        try await check("aide", pinned: true, expected: "")
        if dark && language == .english {
            DesktopLocalization.shared.language = try #require(AppLanguage(rawValue: "ar"))
            try await check("switched-to-ar", pinned: true, expected: "")
            DesktopLocalization.shared.language = language
            try await wait { nodes().contains { text($0) == L10n.text("Home") } }
        }
        try press(row(in: nodes(), pinned: false))
        try await wait { editor(in: host)?.string == draft }
        if dark && ["en", "ar"].contains(language.rawValue) {
            try press(single("home-new-chat", in: nodes()))
            try await wait { editor(in: host)?.string == "" }
            let field = try #require(editor(in: host))
            try #require(window.makeFirstResponder(field))
            let unsent = "Project B432 / 10:45"
            field.insertText(unsent, replacementRange: NSRange(location: 0, length: 0))
            try await wait { nodes().contains { $0.accessibilityIdentifier?() == "home-agent-resume-chat" } }
            try press(row(in: nodes(), pinned: true))
            try await check("with-draft", pinned: true, expected: "")
            try press(single("home-agent-resume-chat", in: nodes()))
            try await wait { editor(in: host)?.string == unsent }
            try press(row(in: nodes(), pinned: false))
            try await wait { editor(in: host)?.string == draft }
        }
        #expect(peer.workspace.state.aideChat?.messages == aide.messages)
        #expect(peer.workspace.state.chats.count == 2 && peer.workspace.state.tasks.isEmpty)
        #expect(peer.initialBodies.isEmpty && peer.attempts.isEmpty && peer.chatCreations.isEmpty)
    }
}
#endif
