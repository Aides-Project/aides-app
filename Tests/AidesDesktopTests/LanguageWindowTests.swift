#if DEBUG
import AidesCore
import AppKit
import Darwin
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run alone in an isolated process. SwiftUI can render outside the task-local
/// scope, so both windows must observe the same live localization as the app.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_LANGUAGE_WINDOWS"] != nil))
struct LanguageWindowTests {
    private let key = "aides.language"

    @Test func switchLanguageInSettingsAndChat() async throws {
        let env = ProcessInfo.processInfo.environment
        let output = try #require(env["AIDES_LANGUAGE_WINDOWS"])
        try #require(output.hasPrefix("/") && !FileManager.default.fileExists(atPath: output))
        let home = try #require(env["HOME"])
        try #require(home.hasPrefix("/private/tmp/aides-language-windows-home.") &&
                     env["CFFIXED_USER_HOME"] == home)
        // Foundation may abbreviate /private/tmp as /tmp. Resolve both
        // names physically before any process-wide test preference is read.
        func physical(_ path: String) throws -> String {
            let bytes = try #require(realpath(path, nil))
            defer { free(bytes) }
            return String(cString: bytes)
        }
        let actual = try physical(NSHomeDirectory())
        let expected = try physical(home)
        try #require(expected == home && actual == home &&
                     (home as NSString).deletingLastPathComponent == "/private/tmp")
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let domain = try #require(DesktopLocalization.isolatedWindowDomain)
        let defaults = try #require(DesktopLocalization.isolatedWindowPreferences)
        defer { defaults.removePersistentDomain(forName: domain) }
        try #require(defaults.object(forKey: key) == nil)
        let languages = AppLanguage.allCases
        let ids = Set(languages.map(\.rawValue))
        // The shipped set is a minimum here. Extra language packs must also
        // appear in the real popup and participate in every keyboard check.
        try #require(Set(["en", "zh-Hans", "zh-Hant", "fr", "es", "ja", "ar"]).isSubset(of: ids))
        try #require(ids.count == languages.count && !ids.contains("system"))
        let otherDomain = "LanguageWindowTests.other." + UUID().uuidString
        let other = try #require(UserDefaults(suiteName: otherDomain))
        defer { other.removePersistentDomain(forName: otherDomain) }
        let fresh = DesktopLocalization(preferences: other, systemLanguages: ["zh-HK"])
        let fromHongKong = ids.contains("zh-HK") ? "zh-HK" : "zh-Hant"
        let fromCanada = ids.contains("fr-CA") ? "fr-CA" : "fr"
        #expect(fresh.language.rawValue == fromHongKong)
        #expect(other.object(forKey: key) == nil)
        fresh.workspaceActivated(systemLanguages: ["zh-HK"])
        #expect(other.string(forKey: key) == fromHongKong)
        other.set("system", forKey: key)
        let secondMac = DesktopLocalization(preferences: other, systemLanguages: ["fr-CA"])
        #expect(secondMac.language.rawValue == fromCanada)
        #expect(other.string(forKey: key) == fromCanada)

        _ = NSApplication.shared
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        for large in [true, false] {
            let target = directory.appending(path: large ? "narrow-dark" : "regular-light")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try await exercise(languages, large: large, directory: target, defaults: defaults)
            #expect(secondMac.language.rawValue == fromCanada)
            #expect(DesktopLocalization(preferences: other, systemLanguages: ["en"]).language == secondMac.language)
        }
    }

    private func exercise(_ languages: [AppLanguage], large: Bool, directory: URL, defaults: UserDefaults) async throws {
        let domain = "LanguageWindowTests.ui." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: domain))
        defer { preferences.removePersistentDomain(forName: domain) }
        preferences.set(large ? "dark" : "light", forKey: "aides.appearance")
        preferences.set(large ? 20 : 13, forKey: DesktopTypography.uiKey)
        preferences.set(large ? 20 : 16, forKey: DesktopTypography.contentKey)
        let localization = DesktopLocalization.shared
        localization.language = .english
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        peer.model = ModelProfile(name: "Atlas", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        peer.state.models = [peer.model]
        peer.state.chats[0].modelID = peer.model.id
        peer.state.supportsLocalSolo = true
        peer.state.tasks = []
        peer.publish()

        let page = WorkspaceView(canvasWorkspace: peer.workspace, updates: DesktopUpdates(), location: .home,
                                 page: .chat(peer.chat.id), settings: nil, search: false)
        let chat = surface(page, size: .init(width: 1060, height: 770), preferences: preferences)
        defer { chat.close() }
        let size = CGSize(width: large ? 390 : 650, height: 570)
        let settings = surface(GeneralSettingsView(), size: size, preferences: preferences)
        defer { settings.close() }
        try await settle(chat) { chat.editor != nil }
        let editor = try #require(chat.editor)
        try #require(chat.makeFirstResponder(editor))
        let draft = "Atlas [[1]] 50%\n雪 / مرحبا"
        editor.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
        let selection = (draft as NSString).range(of: "[[1]]")
        editor.setSelectedRange(selection)
        try await settle(chat) { editor.string == draft && editor.selectedRange() == selection }
        try await check(settings, language: .english)

        // End in English after switching through every other installed pack.
        for target in languages.filter({ $0 != .english }) + [.english] {
            let before = localization.language
            let trigger = try #require(settings.trigger)
            let file = directory.appending(path: target.rawValue)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
            try await move(in: settings, from: before, to: target, languages: languages)
            try capture(try #require(settings.picker), at: file.appending(path: "pending.png"))
            try trigger.keyDown(with: keyEvent(53, in: settings))
            try await settle(settings) { settings.picker == nil }
            #expect(settings.firstResponder === trigger)
            #expect(localization.language == before)
            #expect(defaults.string(forKey: key) == before.rawValue)
            try await check(settings, language: before)

            try await move(in: settings, from: before, to: target, languages: languages)
            try trigger.keyDown(with: keyEvent(36, in: settings))
            try await check(settings, language: target)
            #expect(settings.firstResponder === trigger)
            #expect(localization.language == target)
            #expect(defaults.string(forKey: key) == target.rawValue)
            let reopened = DesktopLocalization(preferences: defaults, systemLanguages: [before.rawValue])
            #expect(reopened.language == target)
            print("Window \(target.rawValue) • \(large ? 390 : 650) pt • \(target.label)")
            try capture(settings, at: file.appending(path: "settings.png"))
            if large && (target == .english || target.layoutDirection == .rightToLeft) {
                try await checkNavigation(language: target, directory: file, preferences: preferences)
            }
            #expect(chat.editor === editor && editor.string == draft && editor.selectedRange() == selection)
            try await checkChat(chat, model: peer.model, language: target, directory: file)
            #expect(chat.editor === editor)
            #expect(editor.string == draft && editor.selectedRange() == selection)
            #expect(peer.workspace.state.chats.first?.messages.map(\.id) == [peer.origin.id])

            let newPanel = surface(GeneralSettingsView(), size: size, preferences: preferences)
            defer { newPanel.close() }
            try await check(newPanel, language: target)
            let current = try #require(newPanel.trigger)
            try #require(current.accessibilityPerformShowMenu())
            try await settle(newPanel) { newPanel.picker?.highlightedID == AnyHashable(target) }
            try capture(try #require(newPanel.picker), at: file.appending(path: "selected.png"))
            try current.keyDown(with: keyEvent(53, in: newPanel))
            try #require(chat.makeFirstResponder(editor))
        }
        #expect(peer.initialBodies.isEmpty && peer.attempts.isEmpty && peer.chatCreations.isEmpty)
        #expect(peer.cancellations.isEmpty && peer.withdrawals.isEmpty && peer.referencePreviews.isEmpty)
    }

    private func checkNavigation(language: AppLanguage, directory: URL, preferences: UserDefaults) async throws {
        let page = ComponentDrivePaging.Page(source: "books", generation: UUID(), number: 2, next: 40, version: nil)
        var moved: [ComponentDrivePaging.Direction] = []
        var back = 0
        let controls = VStack(alignment: .leading, spacing: 20) {
            ManagementSidebarHeader(title: L10n.text("Settings"), identifier: "settings",
                                    back: { back += 1 }, search: { EmptyView() })
            ComponentDrivePager(page: page) { moved.append($0) }
        }.padding(16)
        let window = surface(controls, size: .init(width: 390, height: 174), preferences: preferences)
        defer { window.close() }
        func press(_ name: String) async throws {
            try await settle(window) {
                nodes(in: window).contains { $0.accessibilityIdentifier?() == name }
            }
            let control = try #require(nodes(in: window).first { $0.accessibilityIdentifier?() == name })
            try #require(control.accessibilityPerformPress?() == true, "Unable to press \(name)")
        }
        try await settle(window) { window.rendered.direction == language.layoutDirection }
        try capture(window, at: directory.appending(path: "navigation.png"))
        try await press("settings-back-to-app")
        for direction in ComponentDrivePaging.Direction.allCases {
            try await press("component-drive-books-" + direction.rawValue)
        }
        #expect(back == 1 && moved == [.first, .previous, .next])
    }

    private func check(_ window: Panel, language: AppLanguage) async throws {
        try await settle(window) {
            guard let control = window.trigger else { return false }
            return window.picker == nil && control.isAccessibilityEnabled() &&
                control.accessibilityValue() as? String == language.label(in: language) &&
                control.accessibilityLabel() == L10n.lookup("Language", language: language)
        }
        #expect(window.rendered.locale == language.resolved.locale)
        #expect(window.rendered.direction == language.resolved.layoutDirection)
        if language.rawValue == "ar" { #expect(window.rendered.direction == .rightToLeft) }
    }

    private func move(in window: Panel, from initial: AppLanguage, to target: AppLanguage,
                      languages: [AppLanguage]) async throws {
        let control = try #require(window.trigger)
        let index = try #require(languages.firstIndex(of: target))
        try control.keyDown(with: keyEvent(115, in: window))
        for _ in 0..<index { try control.keyDown(with: keyEvent(125, in: window)) }
        try await settle(window) { window.picker?.confirmationID == AnyHashable(target) }
        let panel = try #require(window.picker)
        let rows = try #require(panel.contentView?.accessibilityChildren() as? [DesktopPickerButton])
        try #require(rows.count == languages.count)
        for (row, language) in zip(rows, languages) {
            #expect(row.accessibilityLabel() == language.label(in: .english))
            #expect(row.isAccessibilitySelected() == (language == initial))
        }
        #expect(rows[index].isAccessibilityFocused())
        #expect(DesktopLocalization.shared.language == initial)
        #expect(window.firstResponder === control)
    }

    private func checkChat(_ window: Panel, model: ModelProfile, language: AppLanguage,
                           directory: URL) async throws {
        try await settle(window) {
            nodes(in: window).contains {
                $0.accessibilityIdentifier?() == "chat-send-draft" && title($0) == ChatView.sendLabel(for: model)
            }
        }
        #expect(window.rendered.locale == language.resolved.locale)
        #expect(window.rendered.direction == language.resolved.layoutDirection)
        try capture(window, at: directory.appending(path: "chat.png"))
        try await settle(window) {
            nodes(in: window).contains {
                ($0.accessibilityIdentifier?() == "chat-options" || title($0) == L10n.text("Chat options"))
                    && $0.accessibilityPerformPress?() == true
            }
        }
        try await settle(window) { window.actions != nil }
        let panel = try #require(window.actions)
        let anchor = try #require(panel.anchor)
        defer { anchor.dismiss() }
        let expected = [L10n.text("Chat memory…"), L10n.text("Archive chat"), L10n.text("Reply preferences…")]
        try await settle(panel) {
            let labels = nodes(in: panel).map { title($0) }
            return expected.allSatisfy { labels.contains($0) }
        }
        try capture(panel, at: directory.appending(path: "chat-options.png"))
    }

    private func nodes(in window: NSWindow) -> [AnyObject] {
        guard let host = window.contentView else { return [] }
        host.layoutSubtreeIfNeeded()
        var owned: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &owned)
        _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
        var pending: [AnyObject] = [host], result: [AnyObject] = []
        var seen = Set<ObjectIdentifier>()
        while let item = pending.popLast(), seen.count < 1_000 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            result.append(item)
            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return result
    }

    private func title(_ node: AnyObject) -> String {
        if let text = node.accessibilityLabel?(), !text.isEmpty { return text }
        if let text = node.accessibilityTitle?(), !text.isEmpty { return text }
        if node.accessibilityRole?() == .staticText, let text: String = node.accessibilityValue?() { return text }
        return ""
    }

    private func keyEvent(_ code: UInt16, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
    }

    private func surface(_ view: some View, size: CGSize, preferences: UserDefaults) -> Panel {
        let panel = Panel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .nonactivatingPanel],
                          backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .background(Probe(display: panel.rendered))
            .desktopWindowStyle().defaultAppStorage(preferences))
        panel.orderBack(nil)
        return panel
    }

    private final class Panel: NSPanel {
        let rendered = Display()
        var editor: ComposerTextView? { contentView.flatMap { find($0, as: ComposerTextView.self) } }
        var trigger: DesktopPickerTrigger? { contentView.flatMap { find($0, as: DesktopPickerTrigger.self) } }
        var picker: DesktopPickerPanel? { childWindows?.compactMap { $0 as? DesktopPickerPanel }.first }
        var actions: DesktopActionMenuPanel? { childWindows?.compactMap { $0 as? DesktopActionMenuPanel }.first }

        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            child.alphaValue = 0
            child.ignoresMouseEvents = true
            super.addChildWindow(child, ordered: place)
        }

        private func find<T: NSView>(_ root: NSView, as type: T.Type) -> T? {
            if let hit = root as? T {
                if hit is DesktopPickerTrigger, hit.accessibilityIdentifier() != "settings-language" { return nil }
                return hit
            }
            for subview in root.subviews {
                if let hit = find(subview, as: type) { return hit }
            }
            return nil
        }
    }

    @MainActor private final class Display {
        var direction: LayoutDirection?
        var locale: Locale?
    }

    private struct Probe: NSViewRepresentable {
        let display: Display
        func makeNSView(context: Context) -> NSView { NSView() }
        func updateNSView(_ nsView: NSView, context: Context) {
            display.direction = context.environment.layoutDirection
            display.locale = context.environment.locale
        }
    }

    private func settle(_ window: NSWindow, at location: Testing.SourceLocation = #_sourceLocation,
                        until ready: () -> Bool) async throws {
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(50))
            window.contentView?.layoutSubtreeIfNeeded()
            if ready() { return }
        }
        let ids = nodes(in: window).compactMap { $0.accessibilityIdentifier?() }.sorted()
        try #require(ready(), "Controls in the synthetic window: \(ids)", sourceLocation: location)
    }

    private func capture(_ window: NSWindow, at url: URL) throws {
        let host = try #require(window.contentView)
        host.layoutSubtreeIfNeeded()
        let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: pixels)
        let image = try #require(pixels.representation(using: .png, properties: [:]))
        try image.write(to: url, options: .withoutOverwriting)
    }
}
#endif
