import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentActivationRuleImpactTests {
    typealias JSON = ComponentJSON
    let item: JSON = .object(["id": .string("package")])
    let source: JSON = .object([
        "id": .string("source"), "installation": .string("package"), "kind": .string("connector"),
        "entry": .string("events"), "version": .number(4), "operations": .array([.string("list")])
    ])
    let adding: JSON = .object([
        "kind": .string("connector"), "entry": .string("events"), "binding": .string("source"),
        "status": .string("ready"), "version": .number(4), "operations": .array([.string("list"), .string("create")])
    ])
    let rule: JSON = .object([
        "id": .string("11111111-01"), "name": .string("Morning"), "binding": .string("source"),
        "bindingVersion": .number(4), "status": .string("ready"), "operation": .string("list")
    ])

    @Test func addingAnUnrelatedActionAlsoRequiresReapproval() throws {
        let suite = "aides.rule-impact." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        let others = [
            rule.updating("binding", .string("other")).updating("name", .string("Other source")),
            rule.updating("bindingVersion", .number(3)).updating("name", .string("Stale")),
            rule.updating("status", .string("revoked")).updating("name", .string("Revoked"))
        ]
        try DesktopLocalization.$shared.withValue(localization) {
            for (language, warning) in [(AppLanguage.english, "approval"), (.simplifiedChinese, "重新核准")] {
                localization.language = language
                let result = ComponentActivationRuleImpact.notice(adding, item: item, areaBindings: [source], rules: [rule] + others)
                let notice = try #require(result)
                #expect(notice.contains(warning))
                #expect(Array(notice.split(separator: "\n").dropFirst()) == ["Morning"])
            }
        }
    }

    @Test func disableDistinguishesSameNamedRulesAndMissingProjections() throws {
        let off = adding.updating("status", .string("unavailable")).updating("shouldDisable", .bool(true))
        let copy = rule.updating("id", .string("22222222-02")).updating("status", .string("paused"))
        let result = ComponentActivationRuleImpact.notice(off, item: item, areaBindings: [source], rules: [rule, copy])
        let notice = try #require(result)
        #expect(notice.contains("Morning (11111111)"))
        #expect(notice.contains("Morning (22222222)"))
        #expect(ComponentActivationRuleImpact.notice(off, item: item, areaBindings: [source], rules: []) == nil)
        #expect(ComponentActivationRuleImpact.notice(off, item: item, areaBindings: [source], rules: nil) != nil)
        for invalid in [source.updating("version", .number(5)), source.updating("installation", .string("other")),
                        source.updating("projects", .array([.string("project")]))] {
            let unknown = ComponentActivationRuleImpact.notice(off, item: item, areaBindings: [invalid], rules: [rule])
            #expect(unknown != nil && unknown?.contains("Morning") == false)
        }
    }

    @Test func unchangedUncommittedAndNewSourcesDoNotRevokeRules() {
        for row in [adding.updating("unchanged", .bool(true)), adding.updating("binding", nil),
                    adding.updating("status", .string("review")), adding.updating("kind", .string("view"))] {
            #expect(ComponentActivationRuleImpact.notice(row, item: item, areaBindings: [source], rules: [rule]) == nil)
        }
    }
}
