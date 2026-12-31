import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentFeatureChoicesTests {
    typealias JSON = ComponentJSON
    private let list = JSON.object(["id": .string("list"), "name": .string("List videos")])
    private let save = JSON.object(["id": .string("save"), "name": .string("保存播放列表")])
    private var row: JSON {
        .object(["entry": .string("video"), "kind": .string("connector"), "status": .string("ready"),
                 "options": .array([list, save]), "selected": .array([.string("list"), .string("save")])])
    }

    @Test func searchingDoesNotRewriteHiddenChoices() {
        let features = ComponentFeatureChoices(row: row, item: .object([:]))
        #expect(features.filtered("LIST") == [list])
        #expect(features.filtered("播放") == [save])
        #expect(features.filtered("").count == 2)
        #expect(!features.visible("unknown"))
        #expect(features.selecting(save, enabled: false) == .array([.string("list")]))
        #expect(features.selected.count == 2)
    }

    @Test func resumingNeverInheritsTheEntirePreviousGrant() {
        let disabled = row.updating("binding", .string("previous")).updating("status", .string("disabled"))
        let legacy = ComponentFeatureChoices(row: disabled, item: .object([:]))
        #expect(!legacy.editable && legacy.selected.isEmpty)
        let eligible = ComponentFeatureChoices(row: disabled.updating("canResume", .bool(true)), item: .object([:]))
        #expect(eligible.editable)
        #expect(eligible.selecting(list, enabled: true) == .array([.string("list")]))
        for reason in ["binding", "expired", "projectRestricted"] {
            #expect(!ComponentFeatureChoices(row: row.updating("reason", .string(reason)), item: .object([:])).editable)
        }
    }

    @Test func changingAccountsDropsOnlyThePreviousSourceDraft() {
        let old: JSON = .object(["video": .array([.string("save")]), "other": .array([.string("read")])])
        let settings: JSON = .object(["connector:video": .bool(false), "view:video": .bool(true)])
        let proposal: JSON = .object(["enabled": settings, "configurations": settings,
                                     "datasets": old, "sources": old, "operations": old])
        let choice: JSON = .object(["id": .string("second"), "version": .number(3)])
        let features = ComponentFeatureChoices(row: row, item: .object([:]))
        let next = features.selectingBinding(choice.updating("name", .string("private")), in: proposal)
        #expect(next["bindings"]?["connector:video"] == choice)
        for key in ["enabled", "configurations"] {
            #expect(next[key] == .object(["view:video": .bool(true)]))
        }
        for key in ["operations", "datasets", "sources"] {
            #expect(next[key] == .object(["other": .array([.string("read")])]))
        }
        #expect(features.selectingBinding(nil, in: next)["bindings"] == nil)
    }

    @Test func destinationsDoNotDiscloseSecretsOrOtherOperations() {
        let read = list.updating("execution", .object(["url": .string("https://user@example.test:444/a?q=private")]))
        let write = save.updating("execution", .object(["url": .string("https://other.test/save")]))
        let item = JSON.object(["connectors": .object(["video": .object(["operations": .array([read, write])])])])
        let features = ComponentFeatureChoices(row: row, item: item)
        #expect(features.targets(for: ["list"]) == ["https://example.test:444"])
        #expect(features.targets(for: []).isEmpty)
    }

    @Test func editsCanRetireAnOldGrantButNotClaimUnapprovedReplacement() {
        let intent = JSON.object(["operations": .object(["video": .array([.string("save")])])])
        let waiting = row.updating("status", .string("unavailable")).updating("reason", .string("dependency"))
        let existing = waiting.updating("binding", .string("original"))
        #expect(ComponentFeatureChoices.unresolved([waiting], intent: intent).isEmpty)
        #expect(ComponentFeatureChoices.unresolved([existing], intent: intent) == [existing])
        let retiring = existing.updating("shouldDisable", .bool(true))
        #expect(ComponentFeatureChoices.unresolved([retiring], intent: intent).isEmpty)
        let other = intent.updating("operations", .object(["other": .array([])]))
        #expect(ComponentFeatureChoices.unresolved([existing], intent: other).isEmpty)
    }

    @MainActor @Test func firstJoinReflectsActualPreviewInBothLanguages() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: defaults)
        let blocked = row.updating("status", .string("needsChoice"))
        DesktopLocalization.$shared.withValue(language) {
            language.language = .english
            #expect(ComponentFeatureChoices.joinAction([blocked]) == "Add and continue setup")
            #expect(ComponentFeatureChoices.joinAction([blocked, row]) == "Add and enable")
            #expect(ComponentFeatureChoices.joinAction([row.updating("unchanged", .bool(true))]) == "Add to Area")
            #expect(ComponentFeatureChoices.joinAction([row.updating("shouldDisable", .bool(true))]) == "Add to Area")
            language.language = .simplifiedChinese
            #expect(ComponentFeatureChoices.joinAction([blocked]) == "加入并继续设置")
            #expect(ComponentFeatureChoices.joinAction([blocked, row]) == "加入并启用")
            #expect(ComponentFeatureChoices.joinAction([row.updating("unchanged", .bool(true))]) == "加入领域")
        }
    }
}
