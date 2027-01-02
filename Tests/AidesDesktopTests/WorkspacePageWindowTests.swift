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

    @Test func snapshotOnlyConnectionShowsSavedAideButCannotBeginSetup() async throws {
        let snapshot = Workspace(preview: true)
        snapshot.state.supportsAide = true
        snapshot.state.chats = []
        #expect(snapshot.isConnected && snapshot.currentWorkspaceID == nil)
        #expect(!snapshot.offersAide)
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        peer.state.supportsAide = true
        peer.publish()
        #expect(peer.workspace.offersAide && peer.workspace.currentWorkspaceID != nil)
        let route = try #require(ChatModelRoute(peer.model, in: peer.state))
        let setup = AideSetup(workspaceID: peer.cursor.workspaceID, expectedRoute: route, name: "Atlas", language: "fr")
        await #expect(throws: CancellationError.self) { try await snapshot.createAide(setup) }
        #expect(snapshot.state.chats.isEmpty)
        snapshot.state.chats = [.aide(name: "Atlas", modelID: peer.model.id, greeting: "Hello")]
        #expect(snapshot.offersAide)
        snapshot.state.supportsAide = false
        #expect(snapshot.offersAide)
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
        for (tag, width) in [("en", 1320), ("zh-Hans", 900), ("ar", 750), ("zh-Hant", 830), ("fr", 760), ("es", 790), ("ja", 815)] {
            let language = try #require(AppLanguage(rawValue: tag))
            DesktopLocalization.shared.language = language
            preferences.set(tag == "ar" ? "dark" : "light", forKey: "aides.appearance")
            preferences.set(width == 750 ? 20 : 13, forKey: DesktopTypography.uiKey)
            preferences.set(width == 750 ? 20 : 16, forKey: DesktopTypography.contentKey)
            if tag == "en" {
                try await inspect(.draft, width: 820, language: language, preferences: preferences,
                                  folder: folder, short: true)
                preferences.set(20, forKey: DesktopTypography.uiKey)
                preferences.set(20, forKey: DesktopTypography.contentKey)
                for route in [Route.draft, .aide] {
                    try await inspect(route, width: 820, language: language, preferences: preferences,
                                      folder: folder, connection: .snapshot)
                }
                preferences.set(13, forKey: DesktopTypography.uiKey)
                preferences.set(16, forKey: DesktopTypography.contentKey)
                try await inspect(.draft, width: 1040, language: language, preferences: preferences,
                                  folder: folder, connection: .downgrade)
            }
            for route in Route.allCases where tag == "en" || route == .draft ||
                (["zh-Hans", "ar"].contains(tag) && [.calendar, .thread, .areaDraft, .projectDraft, .aide].contains(route)) {
                try await inspect(route, width: CGFloat(width), language: language,
                                  preferences: preferences, folder: folder)
            }
        }
    }

    private enum Route: String, CaseIterable {
        case draft, areaDraft, projectDraft, empty, thread, archived, calendar, offline, missing, aide
    }

    private enum Connection: String { case ordinary, snapshot, downgrade }

    private func inspect(_ route: Route, width: CGFloat, language: AppLanguage,
                         preferences: UserDefaults, folder: URL, short: Bool = false,
                         connection: Connection = .ordinary) async throws {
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
        if route == .aide {
            chat = .aide(name: "Atlas", modelID: peer.model.id, greeting: "Hello, **Atlas** [[1]]!")
            peer.state.supportsAide = true
        }
        let project = Project(name: "Sketch", directory: nil, areaID: area.id)
        peer.state.projects = route == .projectDraft ? [project] : []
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
        case .areaDraft: .compose(.init(location: .area(area.id), projectID: nil))
        case .projectDraft: .compose(.init(location: .area(area.id), projectID: project.id))
        case .aide, .thread, .empty, .archived: .chat(chat.id)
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
        // Reopen an old setup route without a sync cursor, or remove the
        // capability while the model picker is mounted at the same revision.
        let workspace = connection == .snapshot ? Workspace(preview: true) : peer.workspace
        if connection != .ordinary {
            workspace.state = peer.state
            workspace.state.supportsAide = true
            try #require(ChatSession(workspace) != nil)
            try #require((workspace.currentWorkspaceID == nil) == (connection == .snapshot))
        }
        let shell = WorkspaceView(canvasWorkspace: workspace, updates: DesktopUpdates(),
                                 location: [.draft, .aide].contains(route) ? .home : .area(area.id),
                                 page: connection == .ordinary ? page : .homeAgent,
                                 settings: nil, search: false, previewSession: connection == .snapshot ? nil : session)
        // Archived rooms are shown outside active navigation.
        let view = Group {
            if short {
                // The scene minimum is 522. Exercise a smaller composer allocation
                // in isolation so the navigation rail cannot set its height.
                ChatView(workspace: peer.workspace, chat: DraftChatLocation.home.makeChat(),
                         draft: .constant(""), draftAttachments: .constant([]),
                         composition: .init(selectModel: { _ in }, send: { _, _, _, _ in
                             Issue.record("A layout check must not send a message")
                         }))
            } else if route == .archived {
                ChatView(workspace: peer.workspace, chat: chat, draft: .constant(""),
                         draftAttachments: .constant([]), composition: nil)
            } else {
                shell
            }
        }
        let size = CGSize(width: width, height: short ? 270 : (connection == .snapshot ? 522 : 750))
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


        let prefix = "\(language.rawValue)-\(route.rawValue)" + (short ? "-short" : "")
            + (connection == .ordinary ? "" : "-" + connection.rawValue)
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
        var hasFirstMessage = false
        func check(_ name: String, folded: Bool = false) async throws {
            try await Task.sleep(for: .milliseconds(480))
            host.layoutSubtreeIfNeeded()
            let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: pixels)
            let png = try #require(pixels.representation(using: .png, properties: [:]))
            try png.write(to: folder.appending(path: "\(prefix)-\(name).png"), options: .withoutOverwriting)
            let titleFrame = try frame("workspace-page-title")
            let list = ChatSidebarSize(windowWidth: width)
            let offset: CGFloat = route == .archived || short ? 0 : (folded ? 52 : 53 + list.clampedWidth(list.minimum * ChatSidebarSize.defaultScale))
            let rtl = language.layoutDirection == .rightToLeft
            let edge = rtl ? width - titleFrame.maxX : titleFrame.minX
            let center: CGFloat = folded ? 64 : 25
            print(prefix, name, "title", titleFrame, "expected", offset + 20, center)
            try #require(abs(edge - offset - 20) < 3 && abs(titleFrame.midY - center) < 3)
            let heading = try single("workspace-page-title")
            let value: String? = heading.accessibilityValue?()
            let expected = switch route {
            case .draft, .areaDraft, .projectDraft: L10n.text("New Chat")
            case .calendar: client.destinations().first { $0.id == "one" }?.name ?? title
            case .missing: L10n.text("Dashboard")
            case .offline: L10n.text("Components")
            default: chat.title
            }
            #expect(value == expected || heading.accessibilityLabel?() == expected)
            if !hasFirstMessage, [.draft, .areaDraft, .projectDraft, .empty].contains(route) {
                let welcome = try single("chat-welcome")
                let hint: String? = welcome.accessibilityValue?()
                #expect(hint == L10n.text("What can I help you with?") ||
                    welcome.accessibilityLabel?() == L10n.text("What can I help you with?"))
                let mark = try frame("chat-welcome")
                let expectedMid = rtl ? (width - offset) / 2 : (width + offset) / 2
                #expect(abs(mark.midX - expectedMid) < 3)
                let send = try frame("chat-send-draft")
                #expect(mark.maxY < send.minY)
                if short {
                    print(prefix, "compact", mark, "send", send)
                    #expect(mark.minY > 50 && send.maxY < size.height)
                }
            } else {
                #expect(matches("chat-welcome").isEmpty)
            }
            if route == .aide {
                let pins = matches("home-aide").filter { $0.accessibilityRole?() == .button }
                #expect(pins.count == 1)
                #expect(matches("aide-greeting").count == 1)
            }
            switch route {
            case .draft, .areaDraft, .projectDraft, .missing, .offline:
                #expect(matches("chat-options").isEmpty)
            case .calendar:
                let footer = try frame("component-footer")
                #expect(abs(footer.maxY - size.height + 12) < 3)
                let manage = try frame("component-page-manage-one")
                #expect(footer.contains(manage.insetBy(dx: 1, dy: 1)))
                #expect(calendar.reads == ["one"])
            case .aide, .thread, .empty, .archived:
                let actions = try frame("chat-options")
                #expect(abs(actions.midY - center) < 3)
                #expect(!titleFrame.intersects(actions))
            }
        }

        if connection == .downgrade {
            try await Task.sleep(for: .milliseconds(480))
            try #require(!matches("aide-setup-next").isEmpty)
            workspace.state.supportsAide = false
        }
        try await check("expanded")
        if connection != .ordinary {
            #expect(matches("aide-setup-next").isEmpty && matches("chat-model-picker").isEmpty)
            #expect(matches("home-aide").isEmpty == (route == .draft))
            #expect(workspace.state.chats.map(\.id) == [chat.id])
        }
        let longDraft = route == .draft && connection == .snapshot
        if longDraft || route == .empty || (route == .projectDraft && language.rawValue == "ar") {
            func composer(_ view: NSView) -> ComposerTextView? {
                if let input = view as? ComposerTextView { return input }
                for child in view.subviews {
                    if let input = composer(child) { return input }
                }
                return nil
            }
            let input = try #require(composer(host))
            try #require(panel.makeFirstResponder(input))
            let draft = longDraft ? (1...16).map { "Paragraph \($0) of the draft" }.joined(separator: "\n")
                : "Water the garden\nSaturday 13:30\nBring the hose"
            input.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
            try await check("draft-lines")
            #expect(composer(host) === input && input.string == draft && panel.firstResponder === input)
            let send = try frame("chat-send-draft")
            #expect(send.maxY <= size.height && send.minY > 50)
            if longDraft {
                let picker = try frame("chat-model-button")
                let field = input.convert(input.visibleRect, to: host)
                print(prefix, "multiline editor", field, "model", picker, "send", send)
                #expect(!field.isEmpty && field.minY > 50 && field.maxY <= send.minY)
                #expect(host.bounds.contains(picker.insetBy(dx: 1, dy: 1)) && !picker.intersects(send))
                #expect(try single("chat-model-button").isAccessibilityEnabled?() == true)
            }
            if route == .empty {
                hasFirstMessage = true
                peer.state.chats[0].messages = [Message("First message on the other device", role: .user)]
                peer.publish()
                try await check("first-message")
                #expect(composer(host)?.string == draft)
            }
        }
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
