import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentFeatureGroupingTests {
    private typealias JSON = ComponentJSON

    private func entry(_ id: String, _ name: String) -> JSON {
        .object(["id": .string(id), "name": .string(name)])
    }

    private var item: JSON {
        let shared = entry("clips", "Clips")
        let manifest: JSON = .object([
            "connectors": .array([entry("clips", "Video channel"), entry("public", "Public search")]),
            "skills": .array([shared]), "views": .array([entry("z", "Library"), shared]),
            "widgets": .array([shared])
        ])
        let sources: JSON = .object([
            "clips": .object(["operations": .array([entry("watch", "Watch"), entry("add", "Add video")])]),
            "public": .object(["operations": .array([entry("watch", "Search public videos")])])
        ])
        return .object(["id": .string("installed"), "manifest": manifest, "connectors": sources])
    }

    private func row(_ kind: String, _ id: String, _ status: String) -> JSON {
        .object(["kind": .string(kind), "entry": .string(id), "status": .string(status)])
    }

    private var rows: [JSON] {
        let source = row("connector", "clips", "needsChoice")
            .updating("reason", .string("account"))
            .updating("selected", .array([.string("watch"), .string("add")]))
            .updating("options", .array([entry("add", "Add video"), entry("watch", "Watch")]))
        let lookup = row("connector", "public", "ready")
            .updating("options", .array([entry("watch", "Search public videos")]))
        return [row("widget", "clips", "unavailable"), row("view", "clips", "ready"),
                row("skill", "clips", "disabled"), lookup, source, row("view", "z", "review")]
    }

    @MainActor @Test func headersAndOrderIgnoreStatusAndPreserveKindScopedIDs() throws {
        let suite = UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: prefs)
        DesktopLocalization.$shared.withValue(language) {
            language.language = .english
            let result = ComponentFeatureGrouping(item: item, rows: rows, query: "")
            #expect(!result.hasUnsupportedRows)
            #expect(result.groups.map(\.title) == ["Connectors", "Skills", "Views", "Widgets"])
            #expect(result.groups.flatMap(\.rows).map(\.activationKey) == [
                "connector:clips", "connector:public", "skill:clips", "view:z", "view:clips", "widget:clips"
            ])
            language.language = .simplifiedChinese
            let manual = ComponentFeatureGrouping(item: item, rows: nil, query: "")
            #expect(manual.groups.map(\.title) == ["连接器", "技能", "视图", "小组件"])
            #expect(manual.groups.flatMap(\.rows).map(\.activationKey) == result.groups.flatMap(\.rows).map(\.activationKey))
            let empty = ComponentFeatureGrouping(item: .object([:]), rows: nil, query: "")
            #expect(empty.emptyMessage == "没有需要配置的功能。")
            let miss = ComponentFeatureGrouping(item: item, rows: rows, query: "nothing matches")
            #expect(miss.groups.isEmpty && miss.emptyMessage == "没有匹配的功能")
        }
    }

    @Test func searchChangesOnlyVisibilityAndOrdersOperationsWithinTheirSource() throws {
        let result = ComponentFeatureGrouping(item: item, rows: rows, query: "  ADD ")
        #expect(result.groups.map(\.kind) == ["connector"])
        let matches = result.groups.flatMap(\.rows)
        #expect(matches.count == 1)
        let source = try #require(matches.first)
        #expect(source == rows.first { $0.activationKey == "connector:clips" })
        let choices = ComponentFeatureChoices(row: source, item: item)
        let visible = choices.visibleOptions("  ADD ")
        #expect(visible.map(\.fieldID) == ["add"])
        let add = try #require(visible.first)
        #expect(choices.selecting(add, enabled: false) == .array([.string("watch")]))
        #expect(choices.visibleOptions("channel").map(\.fieldID) == ["watch", "add"])
        #expect(choices.visibleOptions("").map(\.fieldID) == ["watch", "add"])
        #expect(choices.selected == ["add", "watch"])
    }

    @Test func aMissingPreviewNeverGrantsPermissionsOrOverridesAPartialPreview() throws {
        let manual = ComponentFeatureGrouping(item: item, rows: nil, query: "Watch")
        let source = try #require(manual.groups.first?.rows.first)
        #expect(source.activationKey == "connector:clips")
        #expect(source.items("options").map(\.fieldID) == ["watch", "add"])
        #expect(source["selected"] == nil && source["status"] == nil && source["binding"] == nil)
        let preview = ComponentFeatureGrouping(item: item, rows: [row("skill", "clips", "ready")], query: "")
        #expect(preview.hasUnsupportedRows)
        #expect(preview.groups.map(\.kind) == ["skill"])
    }

    @Test func unsupportedEntriesAndAmbiguousKeysCannotSilentlyDisappearUnderSearch() {
        let future = rows + [row("futureType", "clips", "ready")]
        let mismatched = ComponentFeatureGrouping(item: item, rows: future, query: "not here")
        #expect(mismatched.hasUnsupportedRows && mismatched.groups.isEmpty)
        #expect(mismatched.emptyMessage == nil)
        let duplicate = rows + [row("view", "clips", "disabled")]
        let ambiguous = ComponentFeatureGrouping(item: item, rows: duplicate, query: "")
        #expect(ambiguous.hasUnsupportedRows)
        #expect(!ambiguous.groups.flatMap(\.rows).contains { $0.activationKey == "view:clips" })
        let op = entry("watch", "Watch")
        let invalid = rows.map { $0.activationKey == "connector:clips" ? $0.updating("options", .array([op, op])) : $0 }
        let result = ComponentFeatureGrouping(item: item, rows: invalid, query: "Watch")
        #expect(result.hasUnsupportedRows && result.groups.isEmpty)
    }
}
