#if DEBUG
import AidesCore
import AppKit
import Darwin
import SwiftUI
import Testing
@testable import AidesDesktop

/// The original Chat options button and its menu run inside hidden panels.
/// Mount the reader independently so no foreground sheet or approval is shown.
@MainActor
struct AideActionsWindowTests {
    private final class Panel: NSPanel {
        weak var menuPanel: DesktopActionMenuPanel?

        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            child.alphaValue = 0
            child.ignoresMouseEvents = true
            menuPanel = child as? DesktopActionMenuPanel
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AIDE_ACTIONS_WINDOWS"] != nil))
    func commandsRespectLiveOffersAndKeepTheAideDraft() async throws {
        let env = ProcessInfo.processInfo.environment
        let path = try #require(env["AIDES_AIDE_ACTIONS_WINDOWS"])
        let home = try #require(env["HOME"])
        try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: path))
        try #require(!CloudPreviewData.isPreview && home.hasPrefix("/private/tmp/aides-language-windows-home."))
        try #require((home as NSString).deletingLastPathComponent == "/private/tmp" && env["CFFIXED_USER_HOME"] == home)
        let actual = try #require(realpath(NSHomeDirectory(), nil))
        defer { free(actual) }
        try #require(String(cString: actual) == home)
        let domain = try #require(DesktopLocalization.isolatedWindowDomain)
        let preferences = try #require(DesktopLocalization.isolatedWindowPreferences)
        defer { preferences.removePersistentDomain(forName: domain) }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let app = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            app.finishLaunching()
        }
        for tag in ["en", "zh-Hans", "ar", "zh-Hant", "es", "ja", "fr"] {
            DesktopLocalization.shared.language = try #require(AppLanguage(rawValue: tag))
            preferences.set(tag == "en" ? "light" : "dark", forKey: "aides.appearance")
            preferences.set(tag == "en" ? 13 : 20, forKey: DesktopTypography.uiKey)
            preferences.set(tag == "en" ? 16 : 20, forKey: DesktopTypography.contentKey)
            try await exercise(tag, folder: folder, preferences: preferences)
        }
    }

    private func exercise(_ tag: String, folder: URL, preferences: UserDefaults) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let workspace = peer.workspace
        let template = try #require(AppLanguage.catalog.text("aide.greeting", tag: tag))
        let chat = Chat.aide(name: "Atlas", modelID: peer.model.id,
                             greeting: template.replacingOccurrences(of: "[[1]]", with: "Atlas"))
        let area = Area(name: "Studio", icon: .paintbrush, sortOrder: 0)
        peer.state.areas = [area]
        peer.state.supportsAide = true
        peer.state.chats.append(chat)
        peer.state.tasks[0].status = .waiting
        peer.publish()
        let reading = HomeAgentReading()
        let note = "Atlas 09:30 / 未发送"
        var draft = note
        reading.research.question = "Unsent research"
        var agenda = HomeAgentItem(id: "agenda", version: "v1", kind: .meeting)
        agenda.eventDate = .now.addingTimeInterval(7200)
        agenda.previousEventDate = .now.addingTimeInterval(3600)
        agenda.expiresAt = .now.addingTimeInterval(1800)
        agenda.receiptID = UUID()
        agenda.chatID = peer.chat.id
        agenda.taskID = peer.task.id
        try #require(agenda.sourceTask(in: peer.state)?.id == peer.task.id)
        let unrelated = HomeAgentItem(id: "unrelated", version: "v1", kind: .waiting)
        var removed = HomeAgentItem(id: "expired", version: "v1", kind: .approval)
        removed.expiresAt = .distantPast
        var prior = HomeAgentConversation()
        prior.turns = [.init(question: "Studio 09:30", answer: "Atlas 11:00")]
        var state = HomeAgentSnapshot(workspaceID: peer.cursor.workspaceID, revision: 8)
        state.items = [unrelated, agenda, removed]
        state.scopeQueryVersion = 1
        state.conversations = [prior]
        var requests = [HomeAgentAction]()
        var opened = [HomeAgentItem]()
        var settings = 0
        let api = HomeAgentAPI(fetch: { state }, action: { request in
            requests.append(request)
            try #require(request.action == .open && request.itemID == agenda.id && request.version == agenda.version)
            try #require(request.scopeEdit == nil && request.scopeQuery == nil && request.question == nil)
            return state
        }, claim: { _ in throw CancellationError() })
        workspace.home.connect(workspaceID: state.workspaceID, deviceID: peer.device, revision: state.revision,
                               api: api, notices: .disabled)
        defer { workspace.home.disconnect() }
        await workspace.home.refresh()

        func mount(_ view: some View, size: NSSize) -> Panel {
            let panel = Panel(contentRect: .init(origin: .zero, size: size), styleMask: [.titled, .nonactivatingPanel],
                              backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true
            panel.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
                .environment(\.appearsActive, true).desktopWindowStyle().defaultAppStorage(preferences))
            return panel
        }
        let commands = AideActions(workspace: workspace, reading: reading, settings: { settings += 1 })
        let chatView = ChatView(workspace: workspace, chat: chat, draft: Binding(get: { draft }, set: { draft = $0 }),
                                draftAttachments: .constant([]), composition: nil, aideActions: commands)
        let window = mount(chatView, size: .init(width: 810, height: 740))
        defer { window.menuPanel?.anchor?.dismiss(); window.close() }
        func save(_ panel: NSWindow, _ name: String) throws {
            try #require(!panel.isVisible && panel.alphaValue == 0 && panel.ignoresMouseEvents)
            let view = try #require(panel.contentView)
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let bytes = try #require(rep.representation(using: .png, properties: [:]))
            try bytes.write(to: folder.appending(path: "\(tag)-\(name).png"), options: .withoutOverwriting)
        }
        func settle(_ panel: NSWindow) async throws {
            panel.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            panel.contentView?.layoutSubtreeIfNeeded()
        }
        func buttons(_ id: String, in panel: NSWindow) -> [AnyObject] {
            guard let host = panel.contentView else { return [] }
            var windows: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 20, y: 20)))
            var buttons = [AnyObject]()
            _ = FollowUpInteractionTests().element(in: host) { item in
                if item.accessibilityIdentifier?() == id { buttons.append(item) }
                return false
            }
            return buttons
        }
        func press(_ id: String, in panel: NSWindow, at site: Testing.SourceLocation = #_sourceLocation) throws {
            let all = buttons(id, in: panel)
            try #require(all.count == 1, "\(tag) \(id) has \(all.count) actions", sourceLocation: site)
            let button = all[0]
            try #require(button.isAccessibilityEnabled?() == true && button.accessibilityPerformPress?() == true,
                         "\(tag) \(id)", sourceLocation: site)
        }
        func editor(in view: NSView?) -> ComposerTextView? {
            if let editor = view as? ComposerTextView { return editor }
            for child in view?.subviews ?? [] {
                if let found = editor(in: child) { return found }
            }
            return nil
        }
        // Before setup, the same authorized records are readable without
        // creating a chat or picking a model. No other action belongs here.
        do {
            let session = AideWindowTransport.session()
            defer { session.invalidateAndCancel() }
            let empty = try AideWindowTransport.peer(session)
            var projection = HomeAgentSnapshot(workspaceID: try #require(empty.currentWorkspaceID), revision: 1)
            empty.home.preview(projection)
            try #require(empty.state.chatModels.isEmpty && empty.state.aideChat == nil)
            let setupActions = AideActions(workspace: empty, reading: reading, settings: { settings += 1 })
            let view = AideSetupPage(workspace: empty, manageModels: { _ in Issue.record("Model setup opened") },
                                     records: setupActions, created: { _ in Issue.record("Created a chat") })
            let setup = mount(view, size: .init(width: 390, height: 580))
            defer { setup.menuPanel?.anchor?.dismiss(); setup.close() }
            try await settle(setup)
            let button = "aide-setup-records"
            try #require(buttons(button, in: setup).isEmpty)
            projection = HomeAgentSnapshot(workspaceID: projection.workspaceID, revision: 2)
            projection.items = state.items
            projection.conversations = [prior]
            empty.home.preview(projection)
            try await settle(setup)
            try save(setup, "setup")
            try press(button, in: setup)
            let popup = try #require(setup.menuPanel)
            popup.orderOut(nil)
            try await settle(popup)
            try save(popup, "setup-menu")
            try #require(buttons("aide-approvals", in: popup).count == 1)
            for id in ["aide-tasks", "home-agent-manage", "home-agent-settings"] {
                #expect(buttons(id, in: popup).isEmpty)
            }
            try press("home-agent-history", in: popup)
            try #require(reading.presented && reading.section == .history)
            let records = AideRecords(workspace: empty, reading: reading,
                                      open: { _, _ in Issue.record("Unexpected navigation") })
            let reader = mount(records, size: .init(width: 390, height: 580))
            defer { reader.close() }
            try await settle(reader)
            try press("aide-history-" + prior.id.uuidString, in: reader)
            try await settle(reader)
            try #require(reading.conversation(in: projection) == prior)
            try save(reader, "setup-record")
            try press("aide-records-close", in: reader)
            projection = HomeAgentSnapshot(workspaceID: projection.workspaceID, revision: 3)
            projection.items = [unrelated, removed]
            empty.home.preview(projection)
            try await settle(setup)
            try #require(!reading.presented && buttons(button, in: setup).isEmpty)
            try #require(empty.state.chats.isEmpty && empty.state.chatModels.isEmpty)
        }

        func menu() async throws -> DesktopActionMenuPanel {
            try await settle(window)
            try #require(editor(in: window.contentView)?.string == note)
            try press("chat-options", in: window)
            let popup = try #require(window.menuPanel)
            popup.orderOut(nil)
            try await settle(popup)
            try #require(!popup.isVisible && popup.alphaValue == 0 && popup.ignoresMouseEvents)
            return popup
        }
        func records(_ id: String, section: HomeAgentReading.Section, image: String) async throws -> Panel {
            let popup = try await menu()
            if section == .approvals { try save(popup, "options") }
            try press(id, in: popup)
            try #require(reading.presented && reading.section == section && reading.target == .init())
            let reader = AideRecords(workspace: workspace, reading: reading, open: { item, queued in
                #expect(!queued)
                opened.append(item)
            })
            let panel = mount(reader, size: .init(width: tag == "en" ? 620 : 390, height: 580))
            try await settle(panel)
            try save(panel, image)
            return panel
        }

        do {
            let pending = try await records("aide-approvals", section: .approvals, image: "agenda")
            defer { pending.close() }
            try #require(requests.isEmpty && opened.isEmpty)
            try press("home-agent-open", in: pending)
            try await settle(pending)
            try #require(!reading.presented && requests.count == 1 && opened == [agenda])
        }
        do {
            let history = try await records("home-agent-history", section: .history, image: "history")
            defer { history.close() }
            try press("aide-history-" + prior.id.uuidString, in: history)
            try await settle(history)
            try #require(reading.conversation(in: state) == prior)
            state.conversations = []
            await workspace.home.refresh()
            try await settle(history)
            #expect(!reading.valid(in: state) && reading.conversation(in: state) == nil)
            try save(history, "withdrawn")
            try press("aide-records-close", in: history)
        }
        do {
            let management = try await records("home-agent-manage", section: .management, image: "manage")
            defer { management.close() }
            try press("aide-records-close", in: management)
            let tasks = try await records("aide-tasks", section: .tasks, image: "tasks")
            defer { tasks.close() }
            try #require(!buttons("home-agent-tasks", in: tasks).isEmpty)
            try press("aide-records-close", in: tasks)
        }
        state.items = [unrelated, removed]
        state.scopeQueryVersion = nil
        await workspace.home.refresh()
        let updated = try await menu()
        try save(updated, "no-approvals")
        for id in ["aide-approvals", "home-agent-history", "aide-tasks"] {
            #expect(buttons(id, in: updated).isEmpty)
        }
        try press("home-agent-settings", in: updated)
        #expect(settings == 1 && !reading.presented && !reading.research.presented)
        #expect(draft == note && reading.research.question == "Unsent research")
        #expect(editor(in: window.contentView)?.string == note)
        #expect(peer.attempts.isEmpty && peer.chatCreations.isEmpty && peer.initialBodies.isEmpty)
        #expect(workspace.state.aideChat?.messages == chat.messages && requests.count == 1 && opened == [agenda])
    }
}
#endif
