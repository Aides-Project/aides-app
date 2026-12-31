import AidesCore
import Testing
@testable import AidesDesktop

struct ComponentControlLocalizationTests {
    @Test func callersOnlyTranslateKnownProtocolValues() {
        let callers = ["view", "widget", "agent", "script", "automation", "viewLive", "Page", "ALL"]
        let english = callers.map { ComponentCallerCaption.label($0, language: .english) }
        let chinese = callers.map { ComponentCallerCaption.label($0, language: .simplifiedChinese) }
        #expect(english == ["Page", "Widget", "Agent", "Script", "Automation", "viewLive", "Page", "ALL"])
        #expect(chinese == ["页面", "小组件", "助手", "脚本", "自动化规则", "viewLive", "Page", "ALL"])
    }

    @Test func logCaptionsDoNotAlterFilterCodes() {
        let messages = ComponentCopy(tables: ["zh-Hans": .object(["ui.log.warn": .string("W")])],
                                     preferences: ["zh-Hans"])
        let options = ComponentLogFilter.levels.map { messages.logLevel($0) }
        #expect(options == ["全部级别", "追踪", "调试", "信息", "W", "错误", "致命错误"])
        #expect(ComponentLogFilter.levels == ["all", "trace", "debug", "info", "warn", "error", "fatal"])
        #expect(messages.logLevel("ui.log.warn").isEmpty)
    }

    @Test func onlyGitHubHeadingsUseTranslations() {
        let raw = ComponentJSON.object(["kind": .string("Comment"), "name": .string("Checks"),
                                        "detail": .string("ui.kind.Comments")])
        let response = ComponentJSON.object(["items": .array([raw]), "commentsStatus": .string("ok")])
        let copy = ComponentCopy(tables: [:], preferences: ["zh-Hans"])
        let comments = GitHubPullSection(.comments, result: response, copy: copy)
        #expect(comments.title == "评论")
        #expect(comments.rows == [raw])
        let checks = GitHubPullSection(.checks, result: response, copy: copy)
        #expect(checks.title == "检查")
        #expect(checks.rows.isEmpty)
        #expect(checks.notice == "操作不可用。")
        let package = ComponentCopy(tables: ["fr": .object(["ui.kind.Comments": .string("Commentaires")])],
                                    preferences: ["fr"])
        let french = GitHubPullSection(.comments, result: response, copy: package)
        #expect(french.title == "Commentaires")
        #expect(french.rows == [raw])
    }
}
