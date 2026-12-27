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

    private enum Sample: String, CaseIterable {
        case overview, englishDark, compact, compactEnglish, quiet, noModel, paused, off, details, later, conversation, settings
        var english: Bool { [.englishDark, .compactEnglish, .noModel, .off, .later].contains(self) }
        var dark: Bool { [.englishDark, .compactEnglish, .quiet, .details, .later].contains(self) }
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
        try #require(!window.isVisible && host.bounds.size == size)
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: directory.appending(path: sample.rawValue + ".png"), options: .atomic)
    }
}
#endif
