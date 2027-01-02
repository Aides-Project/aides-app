import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct SettingsHierarchyTests {
    @Test func commonTaskLabelsFindTheRightPageInBothLanguages() {
        let queries: [(SettingsPane, String, String)] = [
            (.general, "Language", "语言"),
            (.appearance, "Theme", "主题"),
            (.models, "Global reply preference", "全局回复偏好"),
            (.homeAgent, "Home notifications", "主页通知"),
            (.usage, "Input tokens", "输入 Token"),
            (.memory, "Standing instructions", "常驻指令"),
            (.permissions, "Operation reviewer", "操作审查模型"),
            (.aboutMe, "Preferred name", "我的称呼"),
            (.server, "Server address", "服务器地址"),
            (.devices, "Pairing code", "配对码"),
            (.accounts, "Add account", "添加账户"),
            (.archivedChats, "Read only", "只读"),
            (.application, "check for updates", "检查更新")
        ]
        #expect(queries.map { $0.0 } == SettingsPane.allCases)
        for query in ["工作区默认时区", "Workspace default", "default time zone"] {
            #expect(SettingsPane.allCases.filter { $0.matches(query) } == [.aboutMe])
        }
        for (page, english, chinese) in queries {
            for query in [english, chinese] {
                #expect(SettingsPane.allCases.filter { $0.matches(query) } == [page])
            }
        }
    }

    @Test func memorySearchOffersActiveActions() {
        for query in ["Allow automatic chat lookup", "允许自动查阅聊天"] {
            #expect(SettingsPane.memory.matches(query))
        }
        for query in ["Local refinement", "本地提炼"] {
            #expect(!SettingsPane.memory.matches(query))
        }
    }

    @Test func homeServicesSearchUsesTheCurrentLanguageAndOnlyActiveControls() throws {
        let suite = "aides.tests.home-services." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        DesktopLocalization.$shared.withValue(localization) {
            for language in AppLanguage.allCases {
                localization.language = language
                #expect(SettingsPane.homeAgent.title == L10n.text("Home services"))
                for key in ["Item categories", "Pause reminders", "Home notifications", "Home sources", "Clear Home data…"] {
                    #expect(SettingsPane.homeAgent.matches(L10n.lookup(key)))
                }
                for retired in ["Inbox", "收件箱", "Ask Home Agent", "询问主页助手", "Home review model",
                                "Proactive suggestions", "主动建议", "Show items in Home", "在主页显示事项"] {
                    #expect(!SettingsPane.homeAgent.matches(retired))
                }
            }
        }
    }

    @Test func discardingNamesTheEditorAndActualHistoryDestinationWithoutSecrets() throws {
        var state = AppState()
        let connection = CloudConnection(method: .openAIKey, account: "private@example.test", credentialRevision: 3)
        state.cloudConnections = [connection]
        var history = SettingsHistory(entry: .usage)
        let step = SettingsHistory.ModelStep.replace(connection.id, revision: 3)
        #expect(history.leave(.model(step), available: { _ in true }) == true)
        history.dirty = true
        let back = try #require(history.target(.back, available: { _ in true }))
        #expect(history.leave(back, available: { _ in true }) == false)
        let description = history.discardMessage(in: state)
        #expect(description.contains(L10n.text("Replace key")))
        #expect(description.contains(SettingsPane.usage.title))
        #expect(!description.contains(connection.id.uuidString))
        #expect(!description.contains("private@example.test"))
        history.pending = nil
        #expect(history.dirty && history.visit.model == step)
        #expect(history.leave(.close, available: { _ in true }) == false)
        let close = history.discardMessage(in: state)
        #expect(close.contains(L10n.text("Replace key")))
        #expect(!close.contains(SettingsPane.usage.title))
        #expect(history.leave(.close, discarding: true, available: { _ in true }) == true)
    }
}
