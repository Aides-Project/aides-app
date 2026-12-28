#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run only in a dedicated test process. No installed app, screen capture,
/// pairing, notification center, workspace directory or saved credentials.
extension HomeAgentDesktopTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_EVIDENCE"] != nil))
    @MainActor func isolatedHomeWindows() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_HOME_EVIDENCE"])
        try #require(path.hasPrefix("/") && !CloudPreviewData.isPreview)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        checkOrdinarySelection()
        let suite = "home-preview-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        // Lazy SwiftUI children may resolve strings outside the current Task.
        // Set only the volatile argument domain of this isolated test process.
        let args = UserDefaults.standard
        let old = args.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { args.setVolatileDomain(old, forName: UserDefaults.argumentDomain) }
        try await DesktopLocalization.$shared.withValue(localization) {
            for sample in Sample.allCases {
                let language: AppLanguage = sample.english ? .english : .simplifiedChinese
                var domain = old
                domain["aides.language"] = language.rawValue
                args.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
                localization.language = language
                defaults.set(sample.theme.rawValue, forKey: DesktopTheme.preferenceKey)
                defaults.set(sample.dark ? "dark" : "light", forKey: "aides.appearance")
                defaults.set(sample.compact ? 20 : 13, forKey: DesktopTypography.uiKey)
                defaults.set(sample.compact ? 28 : 16, forKey: DesktopTypography.contentKey)
                try await capture(sample, in: directory, defaults: defaults)
            }
        }
    }

    @MainActor private func checkOrdinarySelection() {
        let place = HomeChatPosition()
        let editor = ChatComposerFocus()
        let original = ComposerTextView(usingTextLayoutManager: false)
        editor.field = original
        original.string = "Original draft"
        let range = NSRange(location: 3, length: 5)
        original.setSelectedRange(range)
        place.saveSelection(editor)
        let restored = ComposerTextView(usingTextLayoutManager: false)
        editor.field = restored
        restored.string = original.string
        place.restoreSelection(editor)
        #expect(restored.selectedRange() == range)
        place.saveSelection(editor)
        restored.string = "new"
        restored.setSelectedRange(.init(location: 0, length: 0))
        place.restoreSelection(editor)
        #expect(restored.selectedRange() == NSRange(location: 0, length: 0))
    }

    private enum Sample: String, CaseIterable {
        case overview, englishDark, compact, compactEnglish, quiet, noModel, paused, off, details, later, conversation, settings
        case offline, withdrawn, cited, dependency, queue, editing, history, many, interrupted, updatedTask
        var english: Bool { [.englishDark, .compactEnglish, .noModel, .off, .later, .editing, .history, .dependency].contains(self) }
        var dark: Bool { [.englishDark, .compactEnglish, .quiet, .details, .later, .withdrawn, .history, .queue].contains(self) }
        var compact: Bool { self == .compact || self == .compactEnglish }
        var theme: DesktopTheme {
            switch self {
            case .compact, .compactEnglish, .later: .study
            case .englishDark, .paused, .noModel, .conversation: .blueprint
            default: .sunlitIsle
            }
        }
    }

    @MainActor private func capture(_ sample: Sample, in directory: URL, defaults: UserDefaults) async throws {
        let workspace = Workspace(preview: true)
        try #require(workspace.isPreview)
        workspace.state = AppState()
        let model = ModelProfile(name: "Workspace MLX", kind: .mlx, endpoint: "", model: "test", downloadAvailable: true)
        let reading = HomeAgentReading()
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 8)
        let area = Area(name: sample.english ? "Studio" : "工作", icon: .paintbrush, sortOrder: 0)
        let chat = Chat(title: sample.english ? "Review slides for the design presentation" : "答辩演示稿导出", role: .task, areaID: area.id)
        let home = Chat(title: sample.english ? "Plan the week" : "规划这一周", role: .task)
        if sample != .quiet {
            workspace.state.areas = [area]
            workspace.state.chats = [home, chat]
        }
        if sample != .noModel {
            workspace.state.models = [model]
            snapshot.settings.modelID = model.id
            snapshot.modelAvailable = true
        }
        let start = try #require(Calendar.current.nextDate(after: .now, matching: .init(hour: 15, minute: 0), matchingPolicy: .nextTime))
        var linked = HomeAgentItem(id: "linked", version: "revision-a", kind: .meeting)
        linked.areaID = area.id
        linked.chatID = chat.id
        linked.eventDate = start
        linked.previousEventDate = start.addingTimeInterval(7200)
        linked.expiresAt = .now.addingTimeInterval(290)
        var grouped = HomeAgentItem(id: "shared", version: "revision-b", kind: .connection)
        grouped.count = 3
        grouped.sourceNames = sample.english ? ["Import invoices", "Update forecast", "Weekly summary"] : ["发票归档", "更新预算", "每周汇总"]
        var waiting = HomeAgentItem(id: "waiting", version: "revision-c", kind: .waiting)
        waiting.chatID = home.id
        waiting.isRead = true
        snapshot.items = [linked, grouped, waiting]
        switch sample {
        case .quiet: snapshot.items = []
        case .paused:
            snapshot.items = []
            snapshot.settings.pausedUntil = Date.now.addingTimeInterval(3600)
        case .off:
            snapshot.items = []
            snapshot.settings.enabled = false
        case .details:
            linked.isRead = true
            snapshot.items = [linked, grouped, waiting]
            reading.expanded = .init(linked)
        case .later:
            linked.snoozedUntil = Date.now.addingTimeInterval(120)
            grouped.followUntil = Date.now.addingTimeInterval(86400)
            snapshot.items = [grouped, waiting]
            snapshot.snoozed = [linked]
            reading.managing = true
        case .offline:
            reading.draft = "等主机恢复后，我想再核对一下。"
        case .withdrawn:
            reading.reply(to: linked, in: snapshot)
        case .editing:
            snapshot.items = []
        case .interrupted:
            waiting.interrupted = true
            snapshot.items = [waiting]
            reading.expanded = .init(waiting)
        case .queue:
            waiting.blockedCount = 2
            snapshot.items = [waiting]
        case .dependency:
            var change = HomeAgentItem(id: "transfer", version: "paused", kind: .dependency)
            change.chatID = home.id
            change.sourceNames = ["Weekly summary"]
            snapshot.items = [change]
            reading.expanded = .init(change)
        case .many:
            var approval = HomeAgentItem(id: "approval", version: "pending", kind: .approval)
            approval.areaID = area.id
            var automation = HomeAgentItem(id: "automation", version: "failed", kind: .automation)
            automation.areaID = area.id
            snapshot.items += [approval, automation]
        case .history:
            reading.reply(to: linked, in: snapshot)
            reading.draft = "Is there time to update the presentation?"
            reading.overview()
            reading.history = true
            var prior = HomeAgentConversation()
            prior.turns = [.init(question: "What’s still waiting for me?", answer: "One approval.")]
            snapshot.conversations = [prior]
            snapshot.items = []
        case .cited, .updatedTask:
            let message = Message("准备演示材料", role: .user)
            workspace.state.chats[1].messages = [message]
            let task = RunSummary(title: "制作演示稿", chatID: chat.id, inputMessageID: message.id)
            workspace.state.tasks = [task]
            var thread = HomeAgentConversation()
            var turn = HomeAgentConversation.Turn(question: "还有哪些任务？", answer: "演示稿导出还在等你确认。")
            turn.tasks = [.init(chatID: chat.id, taskID: task.id, messageID: message.id, version: "queued")]
            if sample == .updatedTask { turn.updatedTaskIDs = [task.id] }
            thread.turns = [turn]
            snapshot.conversations = [thread]
            reading.select(thread)
            if sample == .updatedTask { reading.draft = "现在进度如何？" }
        case .conversation:
            var thread = HomeAgentConversation()
            thread.itemID = linked.id
            thread.itemVersion = linked.version
            thread.turns = [.init(question: "为什么现在提醒我？", answer: linked.explanation)]
            snapshot.conversations = [thread]
            reading.select(thread)
        default: break
        }
        workspace.home.preview(snapshot)
        if sample == .offline { workspace.connectionError = "Offline" }
        let size = sample.compact ? CGSize(width: 820, height: 522) : CGSize(width: 1230, height: 800)
        let scene = WorkspaceView(canvasWorkspace: workspace, updates: DesktopUpdates(), location: .home,
                                  page: .homeAgent, settings: sample == .settings ? .homeAgent : nil,
                                  search: false, home: reading)
        let root = scene.frame(width: size.width, height: size.height)
            .desktopWindowStyle().defaultAppStorage(defaults)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(45))
        }
        if sample == .editing || sample == .withdrawn {
            let editor = try #require(composer(in: host))
            try #require(window.makeFirstResponder(editor))
            let draft = sample == .editing ? "What changed while I was away?" : "这个事项还能等一会儿吗？"
            editor.insertText(draft, replacementRange: .init(location: 0, length: 0))
            let selection = NSRange(location: 2, length: 3)
            editor.setSelectedRange(selection)
            try await Task.sleep(for: .milliseconds(80))
            let before = editor.convert(NSPoint.zero, to: nil)
            snapshot.items = sample == .editing ? [linked, grouped] : []
            workspace.home.preview(snapshot)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let after = editor.convert(NSPoint.zero, to: nil)
            #expect(abs(before.y - after.y) < 2)
            #expect(composer(in: host) === editor)
            #expect(window.firstResponder === editor)
            #expect(editor.selectedRange() == selection)
            #expect(editor.string == draft)
            #expect(reading.draft == draft)
            if sample == .withdrawn { #expect(reading.question(in: snapshot) == nil) }
        }
        try #require(!window.isVisible && host.bounds.size == size)
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: directory.appending(path: sample.rawValue + ".png"), options: .atomic)
    }

    @MainActor private func composer(in view: NSView) -> ComposerTextView? {
        if let field = view as? ComposerTextView { return field }
        for child in view.subviews {
            if let found = composer(in: child) { return found }
        }
        return nil
    }
}
#endif
