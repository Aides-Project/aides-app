import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

#if DEBUG
struct ComponentFeatureLanguageTests {
    private func inLanguage(_ language: AppLanguage, check: () -> Void) throws {
        let name = "aides-feature-language-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: name))
        defer { preferences.removePersistentDomain(forName: name) }
        let localization = DesktopLocalization(preferences: preferences)
        DesktopLocalization.$shared.withValue(localization) {
            localization.language = language
            check()
        }
    }

    private func model(_ titles: [String], en: [String: ComponentJSON] = [:],
                       zh: [String: ComponentJSON] = [:]) -> ComponentFeatureChoices {
        let ops = titles.enumerated().map { index, name in
            ComponentJSON.object(["id": .string("x\(index)"), "name": .string(name), "selected": .bool(true),
                                  "available": .bool(index != 0)])
        }
        let row = ComponentJSON.object(["kind": .string("connector"), "entry": .string("source"),
                                        "options": .array(ops), "selected": .array(ops.compactMap { $0["id"] })])
        let item = ComponentJSON.object([
            "connectors": .object(["source": .object(["operations": .array(ops)])]),
            "locales": .object(["en": .object(en), "zh-Hans": .object(zh)])
        ])
        return ComponentFeatureChoices(row: row, item: item)
    }

    @Test func legacyOperationsUseExactTitlesAcrossSearchAndReview() throws {
        let names = ["Read calendar", "Save event", "Seven-day agenda", "Schedule or move a meeting",
                     "Search public videos on YouTube", "Work · 工作", "Read calendar (private)"]
        let choices = model(names)
        try inLanguage(.english) {
            #expect(choices.options.map(choices.label) == names)
        }
        try inLanguage(.simplifiedChinese) {
            #expect(choices.options.map(choices.label) == ["读取日历", "保存日程", "七天日程", "安排会议或改期",
                                                       "在 YouTube 搜索公开视频", "Work · 工作", "Read calendar (private)"])
            #expect(choices.filtered("会议") == [choices.options[3]])
            #expect(choices.filtered("SAVE EVENT") == [choices.options[1]])
            #expect(choices.selected.count == names.count)
            let unavailable = ComponentActivationCopy.unavailable(choices.row, item: choices.item)
            #expect(unavailable == "不可用操作\n读取日历")
            #expect(choices.label(choices.options[0].updating("name", .string("Save event"))) == "Save event")
            let other = ComponentFeatureChoices(row: choices.row.updating("entry", .string("other")), item: choices.item)
            #expect(other.label(choices.options[0]) == names[0])
        }
    }

    @Test func meteredOperationsKeepTheirWarningWithAndWithoutBundledCopy() throws {
        let source = "Generate candidates · may use credits"
        for choices in [model([source]), model([source], en: ["op.x0": .string(source)],
                                            zh: ["op.x0": .string("生成候选方案 · 可能消耗额度")])] {
            try inLanguage(.english) {
                #expect(choices.options.map(choices.label) == ["Generate candidates (may use credits)"])
            }
            try inLanguage(.simplifiedChinese) {
                #expect(choices.options.map(choices.label) == ["生成候选方案（可能消耗额度）"])
            }
        }
    }

    @Test func declaredMessagesWinAndAmbiguousOperationKeysNeverRenamePermissions() throws {
        let choices = model(["Read calendar", "Save event", "@l10n:custom", "@l10n:missing"],
                            en: ["op.x0": .string("Read calendar"), "op.x1": .string("Delete event"),
                                 "custom": .string("Read schedule"), "missing": .string("Original")],
                            zh: ["op.x0": .string("查看我的日历"), "op.x1": .string("删除日程"), "custom": .string("查看计划")])
        try inLanguage(.simplifiedChinese) {
            #expect(choices.options.map(choices.label) == ["查看我的日历", "保存日程", "查看计划", "Original"])
        }
    }
}
#endif
