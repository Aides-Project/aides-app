import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct ChatCardViewTests {
    @Test func labelsUseOnlySelectedDeclaredColumnsAndOptions() throws {
        let page = try JSONDecoder().decode(ComponentJSON.self, from: Data(#"""
            {"title":"@l10n:title","emptyState":"@l10n:empty","state":{"draft":"not for cards"},
             "dataSources":[{"id":"other","operation":"unrelated"},{"id":"rows","operation":"list"}],
             "layout":[{"type":"text","text":"@l10n:origin.credit"},
                       {"type":"text","text":"@l10n:hidden.credit","visibleWhen":{"field":"x"}},
                       {"source":"other","columns":{"status":{"label":"@l10n:other"}}},
                       {"children":[{"source":"rows","columns":{"status":{"label":"@l10n:state"},
                         "secret":{"label":"@l10n:private"}},"children":[{"initialField":"status",
                          "options":["open"],"optionLabels":["@l10n:open"]}]}]}]}
            """#.utf8))
        let labels = ServerState.chatLabels(page, definitions: ["locales/en.json":.object([
            "state":.string("Status"), "open":.string("Open"), "other":.string("Other"),
            "origin.credit":.string("Dataset A"), "hidden.credit":.string("Secret"),
            "private":.string("Hidden"), "empty":.string("No results"), "title":.string("List")
        ])], operation:"list", fields:["items.status"])
        #expect(labels["columns"]?["items.status"]?["label"] == .string("@l10n:state"))
        #expect(labels["columns"]?["secret"] == nil)
        #expect(labels["choices"]?["items.status"]?["open"] == .string("@l10n:open"))
        #expect(labels["state"] == nil)
        #expect(labels["credits"] == .array([.string("@l10n:origin.credit")]))
        #expect(labels["locales"]?["en"] == .object([
            "state":.string("Status"), "open":.string("Open"),
            "empty":.string("No results"), "title":.string("List"), "origin.credit":.string("Dataset A")
        ]))
    }
}
