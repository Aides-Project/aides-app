import AidesCore
import Foundation
import Testing

struct ApplePanelLabelTests {
    private typealias Table = [String:[String:[String]]]

    private func table() throws -> Table {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ComponentContract/apple-panel-labels.json")
        return try JSONDecoder().decode(Table.self, from: Data(contentsOf: path))
    }

    @Test func sdkPanelsAndWidgetMatchAllRoutes() throws {
        let expected = try table()
        #expect(expected.count == 6)
        for route in AppleRoute.all {
            for caller in ["view", "widget", "agent"] {
                let labels = route.panelLabels(for: caller).sorted()
                #expect(labels == (expected[route.profile]?[caller] ?? []))
            }
        }
        #expect(AppleRoute.weatherConditionLabel("blowingDust") == "ui.weather.condition.blowingDust")
        #expect(AppleRoute.weatherConditionLabel("future") == nil)
        #expect(AppleRoute.weatherConditionLabel("ui.weather.legal") == nil)
    }

    private func files(_ profile: String, _ english: [String:String], kind: String = "view",
                       caller: String = "view", dependency: String = "optionalRequires",
                       french: [String:String] = [:]) throws -> [String:Data] {
        let route = try #require(AppleRoute.all.first { $0.profile == profile })
        let path = kind + "s/demo.json"
        var item: [String:Any] = ["id":"demo","entry":path]
        if !dependency.isEmpty { item[dependency] = ["connector:custom"] }
        let manifest: [String:Any] = [
            "minAidesVersion":"0.8.1", "connectors":[["id":"custom","entry":"connector/custom.json"]],
            kind + "s":[item]
        ]
        let execution: [String:Any] = ["adapter":"host","version":1,"capability":"apple",
                                       "profile":["id":profile],"action":route.action]
        let shape: [String:Any] = ["type":"object","additionalProperties":false]
        let operation: [String:Any] = [
            "id":route.operation,"availability":[caller],"resources":["apple"],"effects":Array(route.effects),
            "input":shape,"output":shape,"execution":execution
        ]
        var page: [String:Any] = ["presentationVersion":4,"title":"Demo","layout":[["type":"text","text":"Demo"]]]
        if profile == "apple.weather" {
            page["dataSources"] = [["id":"forecast","operation":"forecast","input":[String:String]()]]
        }
        let source: [String:Any] = ["component.json":manifest, path:page,
                                   "connector/custom.json":["operations":[operation]],
                                   "locales/en.json":english,"locales/fr.json":french]
        return try source.mapValues { try JSONSerialization.data(withJSONObject: $0) }
    }

    @Test func allOptionalPanelKeysHaveZeroArguments() throws {
        for (profile, surfaces) in try table() {
            for (kind, keys) in surfaces {
                let valid = Dictionary(uniqueKeysWithValues: keys.map { ($0,"Label") })
                _ = try ComponentMessages.preflight(files(profile,valid,kind:kind,caller:kind,dependency:"requires"))
                _ = try ComponentMessages.preflight(files(profile,[:],kind:kind,caller:kind))
                for key in keys {
                    let invalid = try files(profile,[key:"{value}"],kind:kind,caller:kind)
                    #expect(throws: (any Error).self) { try ComponentMessages.preflight(invalid) }
                }
            }
        }
    }

    @Test func unrelatedLabelsAndTranslationsStaySeparate() throws {
        let key = "ui.notes.limit"
        let custom = [key:"{value}"]
        _ = try ComponentMessages.preflight(files("apple.contacts",custom))
        _ = try ComponentMessages.preflight(files("apple.notes",custom,caller:"agent"))
        _ = try ComponentMessages.preflight(files("apple.notes",custom,dependency:""))
        _ = try ComponentMessages.preflight(files("apple.notes",custom,kind:"widget"))
        _ = try ComponentMessages.preflight(files("apple.notes",["ui.notes.review":"{value}"]))
        _ = try ComponentMessages.preflight(files("apple.weather",["ui.weather.daily":"{value}"],
                                                 kind:"widget",caller:"widget"))
        let missing = try files("apple.notes",[:],french:[key:"Limite"])
        let mismatch = try files("apple.notes",[key:"Limit"],french:custom)
        #expect(throws: (any Error).self) { try ComponentMessages.preflight(missing) }
        #expect(throws: (any Error).self) { try ComponentMessages.preflight(mismatch) }
    }
}
