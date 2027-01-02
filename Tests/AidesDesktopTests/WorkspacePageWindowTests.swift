#if DEBUG
import AidesCore
import AppKit
import Darwin
import SwiftUI
import Testing
@testable import AidesDesktop

/// Full workspace, with real navigation and in-memory synthetic transports.
/// Never show or activate a window in the user's workspace.
@MainActor
struct WorkspacePageWindowTests {
    private final class Panel: NSPanel {
        override var isKeyWindow: Bool { true }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_PAGE_TEMPLATE"] == "1"))
    func workspacePagesUseTheChatHeader() async throws {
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
        for (tag, width) in [("en", 1320), ("zh-Hans", 900), ("ar", 750)] {
            let language = try #require(AppLanguage(rawValue: tag))
            DesktopLocalization.shared.language = language
            preferences.set(tag == "ar" ? "dark" : "light", forKey: "aides.appearance")
            preferences.set(width == 750 ? 20 : 13, forKey: DesktopTypography.uiKey)
            preferences.set(width == 750 ? 20 : 16, forKey: DesktopTypography.contentKey)
            for route in Route.allCases where tag == "en" || route == .calendar || route == .thread || route == .draft {
                try await inspect(route, width: CGFloat(width), language: language,
                                  preferences: preferences, folder: folder)
            }
        }
    }

    private enum Route: String, CaseIterable {
        case draft, empty, thread, archived, calendar, offline, missing
    }

    private func inspect(_ route: Route, width: CGFloat, language: AppLanguage,
                         preferences: UserDefaults, folder: URL) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let title = ["ar": "التقويم", "zh-Hans": "日历"][language.rawValue] ?? "Calendar"
        let calendar = ComponentPageLayoutTests.Host(title: title, source: title + " 3")
        let area = calendar.area
        var chat = Chat(title: route == .thread ? String(repeating: "Atlas / 研讨记录 · ", count: 12) + "B432" : "Atlas",
                        role: .task, areaID: area.id)
        chat.modelID = peer.model.id
        if route == .archived { chat.archivedAt = .now }
        if route != .empty {
            for index in 1...20 {
                chat.messages.append(Message("Discussion \(index) · Working hours", role: .user))
                chat.messages.append(Message("Notes \(index) · Wednesday and Friday, 09:00–10:30.", role: .assistant))
            }
        }
        peer.state.areas = [area]
        peer.state.chats = [chat]
        peer.state.tasks = []
        peer.publish()
        let client = ComponentClient(area: area.id) { try calendar.respond($0) }
        await client.refresh(force: true)
        let session = try #require(AreaSession(preview: peer.workspace, client: client))
        defer { session.invalidate() }
        let page: WorkspacePage = switch route {
        case .draft: .compose(.home)
        case .thread, .empty, .archived: .chat(chat.id)
        case .calendar, .offline: .component("one")
        case .missing: .chat(UUID())
        }
        if route == .offline { peer.workspace.isConnected = false }
        var directories = 0
        let workspaceID = peer.cursor.workspaceID.uuidString
        let memberName = "Calendar • Cedar"
        peer.componentRequest = { fields in
            switch fields["action"] {
            case .string("catalog"):
                try #require(fields["area"] == .string(area.id.uuidString))
                directories += 1
                let snapshot = calendar.catalog()
                let rows = snapshot.items("installations").map { row in
                    let title = row.fieldID == calendar.installation ? memberName : "Other installation"
                    return row.updating("manifest", row["manifest"]!.updating("name", .string(title)))
                }
                return snapshot.updating("workspaceID", .string(workspaceID)).updating("installations", .array(rows))
            case .string("componentPending"): return .object(["items": .array([])])
            case .string("revision"): return .object(["revision": .number(1)])
            default:
                Issue.record("Unexpected setup action \(String(describing: fields["action"]))")
                throw ServerError.invalidResponse
            }
        }
        let shell = WorkspaceView(canvasWorkspace: peer.workspace, updates: DesktopUpdates(),
                                 location: route == .draft ? .home : .area(area.id),
                                 page: page, settings: nil, search: false, previewSession: session)
        // Archived rooms are shown outside active navigation.
        let view = Group {
            if route == .archived {
                ChatView(workspace: peer.workspace, chat: chat, draft: .constant(""),
                         draftAttachments: .constant([]), composition: nil)
            } else {
                shell
            }
        }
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


        let prefix = "\(language.rawValue)-\(route.rawValue)"
        func nodes(in surface: NSView? = nil) -> [AnyObject] {
            let host = surface ?? host
            var windows: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 30, y: 25)))
            var result = [AnyObject]()
            _ = FollowUpInteractionTests().element(in: host) { node in
                result.append(node)
                return false
            }
            return result
        }
        func matches(_ id: String) -> [AnyObject] { nodes().filter { $0.accessibilityIdentifier?() == id } }
        func single(_ id: String) throws -> AnyObject {
            let items = matches(id)
            if items.count != 1 { print(prefix, id, "found", items.count, nodes().compactMap { $0.accessibilityIdentifier?() }) }
            try #require(items.count == 1, "\(prefix): \(id)")
            return items[0]
        }
        func frame(_ id: String) throws -> CGRect {
            let item = try single(id)
            let rect = try #require(item.accessibilityFrame?())
            return host.convert(panel.convertFromScreen(rect), from: nil)
        }
        func check(_ name: String, folded: Bool = false) async throws {
            try await Task.sleep(for: .milliseconds(480))
            host.layoutSubtreeIfNeeded()
            let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: pixels)
            let png = try #require(pixels.representation(using: .png, properties: [:]))
            try png.write(to: folder.appending(path: "\(prefix)-\(name).png"), options: .withoutOverwriting)
            let titleFrame = try frame("workspace-page-title")
            let list = ChatSidebarSize(windowWidth: width)
            let offset: CGFloat = route == .archived ? 0 : (folded ? 52 : 53 + list.clampedWidth(list.minimum * ChatSidebarSize.defaultScale))
            let rtl = language.layoutDirection == .rightToLeft
            let edge = rtl ? width - titleFrame.maxX : titleFrame.minX
            let center: CGFloat = folded ? 64 : 25
            print(prefix, name, "title", titleFrame, "expected", offset + 20, center)
            try #require(abs(edge - offset - 20) < 3 && abs(titleFrame.midY - center) < 3)
            let heading = try single("workspace-page-title")
            let value: String? = heading.accessibilityValue?()
            let expected = switch route {
            case .draft: L10n.text("New Chat")
            case .calendar: client.destinations().first { $0.id == "one" }?.name ?? title
            case .missing: L10n.text("Dashboard")
            case .offline: L10n.text("Components")
            default: chat.title
            }
            #expect(value == expected || heading.accessibilityLabel?() == expected)
            switch route {
            case .draft, .missing, .offline:
                #expect(matches("chat-options").isEmpty)
            case .calendar:
                let footer = try frame("component-footer")
                #expect(abs(footer.maxY - size.height + 12) < 3)
                let manage = try frame("component-page-manage-one")
                #expect(footer.contains(manage.insetBy(dx: 1, dy: 1)))
                #expect(calendar.reads == ["one"])
            case .thread, .empty, .archived:
                let actions = try frame("chat-options")
                #expect(abs(actions.midY - center) < 3)
                #expect(!titleFrame.intersects(actions))
            }
        }

        try await check("expanded")
        if route == .offline {
            let status = try frame("workspace-connection-status")
            #expect(status.minY >= 49)
            #expect(matches("component-footer").isEmpty)
            #expect(nodes().contains { $0.accessibilityLabel?() == L10n.text("Retry") ||
                $0.accessibilityTitle?() == L10n.text("Retry") })
        }
        if route == .thread || route == .calendar {
            func scrolls(_ view: NSView) -> [NSScrollView] {
                let children = view.subviews.flatMap { scrolls($0) }
                if let scroll = view as? NSScrollView { return [scroll] + children }
                return children
            }
            let views = scrolls(host).filter { $0.bounds.width > 340 }
            let scroll = try #require(views.max(by: {
                ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0)
            }))
            let clip = scroll.contentView
            let height = try #require(scroll.documentView?.bounds.height)
            let start = clip.bounds.minY
            try #require(height > clip.bounds.height + 50)
            clip.scroll(to: CGPoint(x: 0, y: start > 50 ? 0 : height - clip.bounds.height))
            scroll.reflectScrolledClipView(clip)
            try await check("scroll")
            #expect(abs(clip.bounds.minY - start) > 45)
            let toggle = try single("chat-sidebar-toggle")
            try #require(toggle.accessibilityPerformPress?() == true)
            try await check("folded", folded: true)
            if route == .calendar {
                let end = try #require(scroll.documentView).bounds.height - clip.bounds.height
                clip.scroll(to: CGPoint(x: 0, y: end))
                scroll.reflectScrolledClipView(clip)
                try await check("last", folded: true)
                #expect(abs(clip.bounds.minY - end) < 3)
            }
        }
        if route == .calendar, language.rawValue == "en" {
            let manager = "component-page-manage-one"
            for visit in 1...2 {
                let button = try single(manager)
                try #require(button.accessibilityPerformPress?() == true)
                var seen = [AnyObject]()
                for _ in 0..<40 {
                    try await Task.sleep(for: .milliseconds(75))
                    guard let surface = panel.attachedSheet?.contentView else { continue }
                    surface.layoutSubtreeIfNeeded()
                    seen = nodes(in: surface)
                    if seen.contains(where: {
                        $0.accessibilityIdentifier?() == "context-installation-" + calendar.installation &&
                        $0.isAccessibilitySelected?() == true
                    }) { break }
                }
                let selection = seen.filter { $0.isAccessibilitySelected?() == true }.compactMap { $0.accessibilityIdentifier?() }
                print("Management:", directories, selection)
                let surface = try #require(panel.attachedSheet?.contentView)
                let pixels = try #require(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
                surface.cacheDisplay(in: surface.bounds, to: pixels)
                let png = try #require(pixels.representation(using: .png, properties: [:]))
                try png.write(to: folder.appending(path: "manage-\(visit).png"), options: .withoutOverwriting)
                try #require(directories > 0)
                try #require(selection.filter { $0.hasPrefix("context-installation-") } ==
                    ["context-installation-" + calendar.installation])
                let done = try #require(seen.first { $0.accessibilityIdentifier?() == "context-settings-done" })
                try #require(done.accessibilityPerformPress?() == true)
                try await Task.sleep(for: .milliseconds(500))
                try #require(panel.attachedSheet == nil && matches(manager).count == 1)
            }
            #expect(calendar.reads == ["one"])
        }
        #expect(peer.attempts.isEmpty && peer.initialSubmissions.isEmpty && peer.chatCreations.isEmpty)
        #expect(peer.workspace.state.chats.map(\.id) == [chat.id])
    }
}
#endif
