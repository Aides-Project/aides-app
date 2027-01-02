#if DEBUG
import AidesCore
import AppKit
import Darwin
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run this filter alone with a fresh language-window HOME. Hit-test the
/// actual workspace divider without activating the app or moving the pointer.
@MainActor
struct ChatSidebarWidthWindowTests {
    private final class Panel: NSPanel {
        override var isKeyWindow: Bool { true }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_SIDEBAR_WIDTH"] == "1"))
    func widthAcrossDragDisclosureAndNavigation() async throws {
        let env = ProcessInfo.processInfo.environment
        let home = try #require(env["HOME"])
        try #require(home.hasPrefix("/private/tmp/aides-language-windows-home.") && env["CFFIXED_USER_HOME"] == home)
        let path = try #require(realpath(NSHomeDirectory(), nil))
        defer { free(path) }
        try #require(String(cString: path) == home && (home as NSString).deletingLastPathComponent == "/private/tmp")
        let output = try #require(env["AIDES_LANGUAGE_WINDOWS"])
        try #require(output.hasPrefix("/") && !FileManager.default.fileExists(atPath: output))
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let domain = try #require(DesktopLocalization.isolatedWindowDomain)
        let preferences = try #require(DesktopLocalization.isolatedWindowPreferences)
        defer { preferences.removePersistentDomain(forName: domain) }
        let app = NSApplication.shared
        let cursor = NSCursor.current
        defer { cursor.set() }
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            app.finishLaunching()
        }
        for tag in ["en", "ar"] {
            let language = try #require(AppLanguage(rawValue: tag))
            DesktopLocalization.shared.language = language
            preferences.set(tag == "ar" ? "dark" : "light", forKey: "aides.appearance")
            for (width, initial) in [(750, 235), (900, 270), (1400, 305)] {
                preferences.set(width == 750 ? 20 : 13, forKey: DesktopTypography.uiKey)
                preferences.set(width == 750 ? 20 : 16, forKey: DesktopTypography.contentKey)
                try await exercise(width: CGFloat(width), initial: CGFloat(initial), language: language,
                                   preferences: preferences, folder: folder)
            }
        }
    }

    private func exercise(width: CGFloat, initial: CGFloat, language: AppLanguage,
                          preferences: UserDefaults, folder: URL) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let area = Area(name: "Studio", icon: .book, sortOrder: 0)
        let project = Project(name: "Calendar", areaID: area.id)
        var chat = Chat(title: "Atlas", role: .task, projectID: project.id, areaID: area.id)
        chat.modelID = peer.model.id
        chat.messages = [peer.origin]
        peer.state.areas = [area]
        peer.state.projects = [project]
        peer.state.chats = [chat]
        peer.state.tasks = []
        peer.publish()
        let draft = "Field notes / ملاحظات"
        let view = WorkspaceView(canvasWorkspace: peer.workspace, updates: DesktopUpdates(), location: .area(area.id),
                                 page: .chat(chat.id), settings: nil, search: false, chatDrafts: [chat.id: draft])
        let size = CGSize(width: width, height: 750)
        let host = NSHostingView(rootView: view.frame(width: width, height: size.height)
            .environment(\.appearsActive, true).desktopWindowStyle().defaultAppStorage(preferences))
        let panel = Panel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .nonactivatingPanel],
                          backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.close() }

        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let match = view as? T { return match }
            for child in view.subviews { if let match = find(type, in: child) { return match } }
            return nil
        }
        func wait(_ ready: () -> Bool, at site: Testing.SourceLocation = #_sourceLocation) async throws {
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(60))
                host.layoutSubtreeIfNeeded()
                if ready() { return }
            }
            let frame = find(ChatSidebarResizeView.self, in: host).map { $0.convert($0.bounds, to: nil) }
            try #require(ready(), "Workspace \(language.rawValue), \(width) pt, divider \(String(describing: frame))", sourceLocation: site)
        }
        // AppKit creates a fresh AX tree for each panel. Prime this process's
        // window list after mounting it, including after a disclosure transition.
        func controls() -> [AnyObject] {
            var windows: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 20, y: 20)))
            var result: [AnyObject] = []
            _ = FollowUpInteractionTests().element(in: host) { node in
                result.append(node)
                return false
            }
            return result
        }
        func control(_ id: String?, label: String, at site: Testing.SourceLocation = #_sourceLocation) async throws -> AnyObject {
            func target() -> AnyObject? {
                let elements = controls()
                if let id, let match = elements.first(where: { $0.accessibilityIdentifier?() == id }) { return match }
                return elements.first { $0.accessibilityLabel?() == label || $0.accessibilityTitle?() == label }
            }
            do {
                try await wait({ target()?.isAccessibilityEnabled?() == true }, at: site)
            } catch {
                print("Missing \(label). Synthetic controls:", controls().compactMap {
                    $0.accessibilityIdentifier?() ?? $0.accessibilityLabel?() ?? $0.accessibilityTitle?()
                })
                throw error
            }
            let item = try #require(target(), sourceLocation: site)
            print("Sidebar \(language.rawValue) AX \(label) id=\(item.accessibilityIdentifier?() ?? "-")")
            return item
        }
        func press(_ id: String?, label: String, at site: Testing.SourceLocation = #_sourceLocation) async throws {
            let item = try await control(id, label: label, at: site)
            try #require(item.accessibilityPerformPress?() == true, "Could not press \(label)", sourceLocation: site)
        }
        func save(_ name: String) throws {
            let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: pixels)
            let png = try #require(pixels.representation(using: .png, properties: [:]))
            try png.write(to: folder.appending(path: "\(language.rawValue)-\(Int(width))-\(name).png"), options: .withoutOverwriting)
        }
        let rtl = language.layoutDirection == .rightToLeft
        func edge(_ list: CGFloat) -> CGFloat { rtl ? width - 52 - 1 - list : 52 + 1 + list }
        // SwiftUI can put the grip at its final position while the list is
        // still sliding and fading in. Compare rendered list pixels, excluding
        // the divider highlight and the blinking cursor in the composer.
        func waitForListToSettle(_ list: CGFloat) async throws {
            let region = NSRect(x: rtl ? edge(list) + 8 : 52 + 1 + 8, y: 44,
                                width: list - 16, height: host.bounds.height - 88)
            try await Task.sleep(for: .milliseconds(250))
            var previous: Data?
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(80))
                host.layoutSubtreeIfNeeded()
                let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: region))
                host.cacheDisplay(in: region, to: pixels)
                let image = try #require(pixels.representation(using: .png, properties: [:]))
                if image == previous { return }
                previous = image
            }
            struct SidebarStillAnimating: Error {}
            throw SidebarStillAnimating()
        }
        func check(_ list: CGFloat) async throws -> ChatSidebarResizeView {
            let x = edge(list)
            try await wait {
                guard let grip = find(ChatSidebarResizeView.self, in: host) else { return false }
                return abs(grip.convert(grip.bounds, to: nil).midX - x) < 0.5
            }
            let grip = try #require(host.hitTest(NSPoint(x: x, y: host.bounds.midY)) as? ChatSidebarResizeView)
            #expect(grip.bounds.width == 12)
            for dx: CGFloat in [-5, 5] {
                #expect(host.hitTest(NSPoint(x: x + dx, y: host.bounds.midY)) === grip)
            }
            if let editor = find(ComposerTextView.self, in: host) {
                let rect = editor.convert(editor.bounds, to: nil)
                #expect(rect.width > 0 && rect.minX >= 0 && rect.maxX <= width)
                #expect(rtl ? rect.maxX <= x : rect.minX >= x)
            }
            return grip
        }
        func event(_ type: NSEvent.EventType, list: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: .init(x: edge(list), y: host.bounds.midY),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        try await wait { find(ComposerTextView.self, in: host)?.string == draft }
        var grip = try await check(initial)
        try save("default")
        guard width == 900 else { return }
        for (before, after): (CGFloat, CGFloat) in [(270, 250), (250, 300)] {
            grip.mouseDown(with: try event(.leftMouseDown, list: before))
            grip.mouseDragged(with: try event(.leftMouseDragged, list: after))
            let preview = try await check(after)
            #expect(preview === grip)
            grip.mouseUp(with: try event(.leftMouseUp, list: after))
            grip = try await check(after)
        }
        try save("resized")
        try await press("chat-sidebar-toggle", label: L10n.text("Toggle sidebar"))
        try await wait { find(ChatSidebarResizeView.self, in: host) == nil }
        try save("collapsed")
        try await press("chat-sidebar-toggle", label: L10n.text("Toggle sidebar"))
        _ = try await check(300)
        try await waitForListToSettle(300)
        _ = try await check(300)
        try save("reopened")
        try await press("area-dashboard-button", label: L10n.text("Dashboard"))
        try await wait { find(ComposerTextView.self, in: host) == nil }
        _ = try await check(300)
        try save("dashboard")
        try await press(nil, label: chat.title)
        try await wait { find(ComposerTextView.self, in: host)?.string == draft }
        _ = try await check(300)
        // AX increments express width, irrespective of the sidebar's edge.
        for increment in [true, false] {
            let item = try await control("chat-list-divider", label: L10n.text("Chat list width"))
            let adjusted = increment ? item.accessibilityPerformIncrement?() : item.accessibilityPerformDecrement?()
            try #require(adjusted == true)
            _ = try await check(increment ? 316 : 300)
        }
        #expect(peer.initialBodies.isEmpty && peer.attempts.isEmpty && peer.chatCreations.isEmpty)
    }
}
#endif
