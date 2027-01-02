#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Opt in only in a dedicated process with an empty temporary home. No window
/// is ordered on screen. A preview snapshot gives us no live research lease.
@MainActor
struct HomePageTemplateWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_TEMPLATE_EVIDENCE"] != nil))
    func inboxHeaderAndReadingStates() async throws {
        let env = ProcessInfo.processInfo.environment
        let path = try #require(env["AIDES_HOME_TEMPLATE_EVIDENCE"])
        let home = try #require(env["HOME"])
        try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: path))
        try #require(!CloudPreviewData.isPreview && home == env["CFFIXED_USER_HOME"])
        let base = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        let tmp = URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath().path
        try #require((home as NSString).deletingLastPathComponent == "/private/tmp")
        try #require((base as NSString).deletingLastPathComponent == tmp)
        try #require(URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path == base)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let args = UserDefaults.standard
        let key = UserDefaults.argumentDomain
        let old = args.volatileDomain(forName: key)
        defer {
            args.removeVolatileDomain(forName: key)
            args.setVolatileDomain(old, forName: key)
        }
        let languages = AppLanguage.allCases
        try #require(languages.contains(.english) && languages.contains(.simplifiedChinese))
        for language in languages {
            // AppKit may lay out lazy descendants outside the test's task.
            var domain = old
            domain["aides.language"] = language.rawValue
            args.removeVolatileDomain(forName: key)
            args.setVolatileDomain(domain, forName: key)
            let suite = "Aides.HomePageTemplate." + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let localization = DesktopLocalization(preferences: defaults)
            localization.language = language
            try await DesktopLocalization.$shared.withValue(localization) {
                for narrow in [true, false] {
                    defaults.set(narrow ? "dark" : "light", forKey: "aides.appearance")
                    defaults.set(narrow ? 20 : 13, forKey: DesktopTypography.uiKey)
                    defaults.set(narrow ? 20 : 16, forKey: DesktopTypography.contentKey)
                    let folder = directory.appending(path: language.rawValue + (narrow ? "-390" : "-520"))
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                    try await exercise(narrow: narrow, defaults: defaults, folder: folder)
                }
            }
        }
    }

    private func exercise(narrow: Bool, defaults: UserDefaults, folder: URL) async throws {
        let workspace = Workspace(preview: true)
        try #require(workspace.isPreview)
        workspace.state = AppState()
        workspace.state.inputPolicyVersion = AppState.currentInputPolicy
        let model = ModelProfile(name: "Atlas", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        workspace.state.models = [model]
        let reading = HomeAgentReading()
        let saved = "Atlas 09:00"
        var thread = HomeAgentConversation()
        thread.turns = [.init(question: "Atlas 2027", answer: "01 / 02")]
        reading.select(thread)
        reading.draft = saved
        reading.overview()
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 8)
        snapshot.research = []
        snapshot.settings.modelID = model.id
        snapshot.modelAvailable = true
        snapshot.conversations = [thread]
        workspace.home.preview(snapshot)
        var settingsOpened = 0
        let size = CGSize(width: narrow ? 390 : 520, height: narrow ? 522 : 700)
        let page = HomeAgentPage(workspace: workspace, reading: reading, covered: false,
                                 settings: { settingsOpened += 1 },
                                 open: { _, _ in Issue.record("Unexpected source navigation") })
            .frame(width: size.width, height: size.height)
            .desktopWindowStyle().defaultAppStorage(defaults)
        let host = NSHostingView(rootView: page)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .titled,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        defer {
            window.makeFirstResponder(nil)
            window.close()
        }
        let inbox = L10n.text("Inbox")
        let main = ["home-research", "home-agent-drafts", "home-agent-manage", "home-agent-settings"]
        try await settle(host)
        try check(window, title: inbox, buttons: main)
        try save(window, in: folder, name: "empty")
        let editor = try #require(composer(in: host))
        try #require(window.makeFirstResponder(editor))
        let draft = "Atlas 10:30"
        editor.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
        let selection = (draft as NSString).range(of: "10:30")
        editor.setSelectedRange(selection)
        try await settle(host)
        try #require(reading.draft == draft)
        let oldPosition = editor.convert(NSPoint.zero, to: nil)
        var item = HomeAgentItem(id: "one", version: "v1", kind: .waiting)
        item.isRead = true
        snapshot.items = [item]
        workspace.home.preview(snapshot)
        try await settle(host)
        let reveal = "home-agent-reveal-updates"
        try check(window, title: inbox, buttons: main + [reveal])
        #expect(composer(in: host) === editor && window.firstResponder === editor)
        #expect(editor.string == draft && editor.selectedRange() == selection)
        #expect(abs(editor.convert(NSPoint.zero, to: nil).y - oldPosition.y) < 2)
        try save(window, in: folder, name: "updates")
        try await press(reveal, in: window)
        try check(window, title: inbox, buttons: main)
        #expect(!nodes(window).contains { $0.accessibilityIdentifier?() == reveal })
        try save(window, in: folder, name: "inbox")
        try await press("home-agent-settings", in: window)
        #expect(settingsOpened == 1 && reading.draft == draft)
        try await press("home-agent-drafts", in: window)
        try #require(reading.history && !reading.managing)
        try check(window, title: L10n.text("Home conversations"),
                  buttons: ["home-agent-back", "home-research", "home-agent-manage", "home-agent-settings"])
        try save(window, in: folder, name: "history")
        try await press("home-agent-restore-draft", in: window)
        try #require(reading.target.conversation == thread.id && reading.draft == saved)
        try check(window, title: inbox, buttons: main + ["home-agent-back"])
        try save(window, in: folder, name: "conversation")
        try await press("home-agent-back", in: window)
        try #require(!reading.history && reading.draft == draft)
        try await press("home-agent-manage", in: window)
        try #require(reading.managing && !reading.history)
        try check(window, title: L10n.text("Manage"),
                  buttons: ["home-agent-back", "home-research", "home-agent-drafts", "home-agent-settings"])
        try save(window, in: folder, name: "manage")
        try await press("home-agent-back", in: window)
        #expect(!reading.managing && reading.draft == draft)
        workspace.connectionError = "Offline"
        try await settle(host)
        try check(window, title: inbox, buttons: [])
        let offline = nodes(window)
        let forbidden = Set(main + ["home-agent-back", "home-agent-send", reveal])
        #expect(!offline.contains { forbidden.contains($0.accessibilityIdentifier?() ?? "") })
        #expect(composer(in: host)?.string == draft)
        #expect(reading.draft == draft && !reading.sending && !reading.research.presented)
        try save(window, in: folder, name: "offline")
    }

    private func settle(_ host: NSView) async throws {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(140))
        host.layoutSubtreeIfNeeded()
    }

    private func nodes(_ window: NSWindow) -> [AnyObject] {
        guard let host = window.contentView else { return [] }
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
        var pending: [AnyObject] = [host]
        var seen = Set<ObjectIdentifier>()
        var result: [AnyObject] = []
        while let node = pending.popLast() {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            result.append(node)
            pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return result
    }

    private func check(_ window: NSWindow, title: String, buttons: [String]) throws {
        let view = try #require(window.contentView)
        let bounds = window.convertToScreen(view.convert(view.bounds, to: nil))
        let bar = CGRect(x: bounds.minX, y: bounds.maxY - 50, width: bounds.width, height: 50)
        let elements = nodes(window)
        let headers = elements.filter { $0.accessibilityIdentifier?() == "home-agent-header" }
        try #require(headers.count == 1)
        let titles = elements.filter { $0.accessibilityIdentifier?() == "workspace-page-title" }
        try #require(titles.count == 1)
        let node = titles[0]
        let value: String? = node.accessibilityValue?()
        let labels = [node.accessibilityLabel?(), node.accessibilityTitle?(), value].compactMap { $0 }
        #expect(labels.contains(title))
        let titleFrame = try #require(node.accessibilityFrame?())
        #expect(abs(titleFrame.midY - bar.midY) < 3)
        let leading = DesktopLocalization.shared.language.layoutDirection == .rightToLeft
            ? bar.maxX - titleFrame.maxX : titleFrame.minX - bar.minX
        #expect(abs(leading - 20) < 3)
        #expect(bar.insetBy(dx: -1, dy: -1).contains(titleFrame) && titleFrame.width > 0)
        var occupied = [titleFrame]
        for id in buttons {
            let matches = elements.filter { $0.accessibilityIdentifier?() == id && $0.accessibilityRole?() == .button }
            try #require(matches.count == 1, "\(id) in \(title)")
            let frame = try #require(matches[0].accessibilityFrame?())
            #expect(!frame.isEmpty && bar.insetBy(dx: -1, dy: -1).contains(frame), "\(id) \(frame) in \(bar)")
            #expect(!occupied.contains { $0.intersects(frame.insetBy(dx: 1, dy: 1)) }, "\(id) overlaps its neighbor")
            if id == "home-research" { #expect(matches[0].isAccessibilityEnabled?() == false) }
            occupied.append(frame)
        }
    }

    private func press(_ id: String, in window: NSWindow) async throws {
        let button = try #require(nodes(window).first {
            $0.accessibilityIdentifier?() == id && $0.isAccessibilityEnabled?() == true
        }, "\(id)")
        try #require(button.accessibilityPerformPress?() == true, "\(id)")
        try await settle(try #require(window.contentView))
    }

    private func composer(in view: NSView) -> ComposerTextView? {
        if let field = view as? ComposerTextView { return field }
        for child in view.subviews {
            if let found = composer(in: child) { return found }
        }
        return nil
    }

    private func save(_ window: NSWindow, in folder: URL, name: String) throws {
        try #require(!window.isVisible && window.alphaValue == 0)
        let view = try #require(window.contentView)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: folder.appending(path: name + ".png"), options: .withoutOverwriting)
    }
}
#endif
