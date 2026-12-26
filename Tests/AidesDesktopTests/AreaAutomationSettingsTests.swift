import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AreaAutomationSettingsTests {
    typealias Value = ComponentJSON

    @Test func effectivePauseAndConfiguredPauseStayDistinct() {
        let rule = Value.object(["trigger": .string("manual"), "enabled": .bool(true), "configuredEnabled": .bool(true),
                                 "status": .string("ready"), "spent": .number(1), "budget": .number(2)])
        #expect(AreaRulePolicy.canRun(rule, area: true, issue: false))
        #expect(!AreaRulePolicy.canRun(rule, area: true, issue: true))
        #expect(!AreaRulePolicy.canRun(rule.updating("trigger", .string("record")), area: true, issue: false))
        let hostPaused = rule.updating("enabled", .bool(false)).updating("status", .string("paused"))
        #expect(AreaRulePolicy.configured(hostPaused))
        #expect(!AreaRulePolicy.canRun(hostPaused, area: true, issue: false))
        #expect(!AreaRulePolicy.canToggle(hostPaused, area: false, issue: false))
        #expect(AreaRulePolicy.canToggle(hostPaused, area: true, issue: true))
        let paused = hostPaused.updating("configuredEnabled", .bool(false))
        #expect(AreaRulePolicy.canToggle(paused, area: true, issue: false))
        #expect(!AreaRulePolicy.canToggle(paused, area: true, issue: true))
        #expect(!AreaRulePolicy.canToggle(paused.updating("spent", .number(2)), area: true, issue: false))
        #expect(!AreaRulePolicy.canToggle(paused.updating("status", .string("revoked")), area: true, issue: false))
        #expect(!AreaRulePolicy.canRun(rule.updating("status", .string("running")), area: true, issue: false))
    }

    @Test func aReadyRuleStillWarnsWhenItsReceivingMacCannotDeliver() {
        let rule = Value.object(["trigger": .string("record"), "status": .string("ready"),
                                 "permission": .string("denied"), "enabled": .bool(true)])
        #expect(RuleDisclosure.notificationIssue(rule, language: .english)?.contains("receiving Mac") == true)
        #expect(RuleDisclosure.notificationIssue(rule, language: .simplifiedChinese)?.contains("系统设置") == true)
        #expect(RuleDisclosure.notificationIssue(rule.updating("permission", .string("authorized"))) == nil)
        #expect(RuleDisclosure.notificationIssue(rule.updating("enabled", .bool(false))) == nil)
        #expect(RuleDisclosure.notificationIssue(rule.updating("trigger", .string("schedule"))) == nil)
    }

    @Test func scheduleKeepsZoneAndLocalizedWeekday() {
        let daily = Value.object(["trigger": .string("schedule"), "schedule": .string("09:00"),
                                  "timeZone": .string("Asia/Shanghai")])
        let weekly = daily.updating("weekday", .number(2))
        let en = AreaRulePolicy.schedule(weekly, language: .english)
        let zh = AreaRulePolicy.schedule(weekly, language: .simplifiedChinese)
        #expect(en.contains("Monday") && en.contains("09:00") && en.contains("Asia/Shanghai"))
        #expect(zh.contains("星期一") && zh.contains("09:00") && zh.contains("Asia/Shanghai"))
        #expect(AreaRulePolicy.schedule(daily, language: .english).contains("Daily"))
        #expect(AreaRulePolicy.schedule(daily, language: .simplifiedChinese).contains("每天"))
        #expect(!AreaRulePolicy.schedule(weekly.updating("weekday", .number(99)), language: .english).contains("Daily"))
    }

    @MainActor @Test func choicesRequireAreaGrantAutomationAndMatchingCapabilities() async {
        let area = UUID()
        let source = Value.object(["id": .string("a"), "kind": .string("connector"), "enabled": .bool(true),
                                   "area": .string(area.uuidString), "installation": .string("sample"),
                                   "entry": .string("inbox"), "operations": .array([.string("read")])])
        let op = Value.object(["id": .string("read"), "availability": .array([.string("automation")]),
                               "effects": .array([.string("read")])])
        let connector = Value.object(["operations": .array([op, op.updating("id", .string("not-granted"))])])
        let package = Value.object(["id": .string("sample"), "connectors": .object(["inbox": connector])])
        let project = source.updating("projects", .array([.string(UUID().uuidString)]))
        let catalog = Value.object(["revision": .number(1), "installations": .array([package]),
            "bindings": .array([source, project, source.updating("enabled", .bool(false)), source.updating("operations", .array([]))])])
        let client = ComponentClient(area: area) { _ in catalog }
        await client.refresh(force: true)
        #expect(AreaRulePolicy.sources(in: client) == [source])
        #expect(AreaRulePolicy.operations(source, connector: connector) == [op])
        let other = ComponentClient(area: UUID()) { _ in catalog }
        await other.refresh(force: true)
        #expect(AreaRulePolicy.sources(in: other).isEmpty)
        #expect(AreaRulePolicy.modes(refresh: true, hasDataset: true, hasNotices: true) == ["schedule"])
        #expect(AreaRulePolicy.modes(refresh: false, hasDataset: false, hasNotices: false) == ["manual", "schedule", "external"])
        #expect(AreaRulePolicy.modes(refresh: false, hasDataset: true, hasNotices: true).contains("record"))
    }
}
