#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct NativeCountLocalizationTests {
    @Test func queuedFollowUpsAndGroupedAutomationsStayDistinctInBothLanguages() throws {
        let suite = "aides.tests.home-counts." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let copy = DesktopLocalization(preferences: defaults)
        DesktopLocalization.$shared.withValue(copy) {
            var connection = HomeAgentItem(id: "link", version: "one", kind: .connection)
            var waiting = HomeAgentItem(id: "reply", version: "two", kind: .waiting)
            waiting.blockedCount = 1
            copy.language = .english
            #expect(connection.title == "1 automation needs a connection restored")
            #expect(waiting.impact == "1 more task is queued in this chat.")
            waiting.queuedMessageID = UUID()
            #expect(waiting.impact == "Your follow-up is queued and hasn’t changed the task.")
            waiting.queuedMessageID = nil
            connection.count = 2
            waiting.blockedCount = 2
            #expect(connection.title == "2 automations need the same connection restored")
            #expect(waiting.impact == "2 more tasks are queued in this chat.")
            copy.language = .simplifiedChinese
            #expect(connection.title == "2 项自动化在等你恢复这项连接")
            #expect(waiting.impact == "这段对话还有 2 项任务排队。")
        }
    }

    @Test func accountGroupsKeepTheirStatusAndOrigin() throws {
        let suite = "aides.tests.account-counts." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let copy = DesktopLocalization(preferences: defaults)
        let rows = [AccountConnectionStatus.active, .paused, .active].map { status in
            AccountConnectionSummary(id: UUID(), installation: UUID(), component: "fixture", entry: "demo",
                                     declaration: "demo", method: "api", name: "Untitled", scopes: [],
                                     owner: nil, paused: status == .paused, status: status, bindings: [])
        }
        let account = WorkspaceAccountSummary(id: UUID(), provider: "Demo", name: "[[1]]", paused: false,
                                              category: nil, expectedExpiry: nil, reminderEnabled: false, connections: rows)
        DesktopLocalization.$shared.withValue(copy) {
            copy.language = .english
            #expect(account.connectionSummary == "3 connections\nConnected (2)\nPaused (1)")
            copy.language = .simplifiedChinese
            #expect(account.connectionSummary == "3 条连接\n已连接 (2)\n已暂停 (1)")
            #expect(account.connections == rows && account.displayName(in: [account]) == "[[1]]")
        }
    }

    @Test func fileChangeCountCanMoveWithoutSubstitutingTheProjectNameAgain() {
        let project = "Swift [[1]] 50%"
        let key = "chat.project.fileChanges"
        #expect(L10n.plural(key, count: 1, values: [project], language: .english) == "[Swift [[1]] 50%] 1 file change")
        #expect(L10n.plural(key, count: 2, values: [project], language: .english) == "[Swift [[1]] 50%] 2 file changes")
        #expect(L10n.plural(key, count: 2, values: [project], language: .simplifiedChinese) == "［Swift [[1]] 50%］2 项文件变更")
        #expect(L10n.plural("homeResearch.requestsSent", count: 0, language: .english) == "0 requests sent")
        #expect(L10n.plural("homeResearch.requestsSent", count: 1, language: .english) == "1 request sent")
        #expect(L10n.plural("homeResearch.requestsSent", count: 2, language: .english) == "2 requests sent")
        #expect(L10n.plural("cloudProvider.availableModels", count: 2, language: .english) == "2 available models")
    }
}
#endif
