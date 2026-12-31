#if DEBUG
import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct AreaRuleSourceTests {
    @Test func inputsRespectTheAutomationEnvelopeAndActiveBindingOnly() async throws {
        let area = UUID(), id = UUID().uuidString, dataset = UUID().uuidString
        let schema = ComponentJSON.object(["type": .string("object"), "additionalProperties": .bool(false),
            "properties": .object([
                "library": .object(["type": .string("string"), "format": .string("dataset")]),
                "reader": .object(["type": .string("string"), "format": .string("account")]),
                "shelf": .object(["type": .string("string"), "format": .string("resource")]),
                "text": .object(["type": .string("string")])
            ])])
        let binding = ComponentJSON.object(["dataset": .string(dataset), "connection": .string(id),
                                            "resources": .array([.string("current")])])
        let input = ComponentJSON.object(["library": .string(dataset), "reader": .string(id), "shelf": .string("current")])
        let client = ComponentClient(area: area) { request in
            if request["action"] == .string("revision") { return .object(["revision": .number(1)]) }
            #expect(request["action"] == .string("catalog"))
            return .object(["revision": .number(1), "areaEnabled": .bool(true), "installations": .array([]),
                "datasets": .array([dataset, "other"].map { .object(["id": .string($0), "area": .string(area.uuidString)]) }),
                "connections": .array([id, "other"].map { .object(["id": .string($0)]) })])
        }
        await client.refresh()
        let active = AreaRuleSource.references(for: binding, in: client)
        #expect(ComponentConfiguration.validReferences(schema: schema, value: input, references: active))
        #expect(!ComponentConfiguration.validReferences(schema: schema, value: input, references: [:]))
        for key in ["library", "reader", "shelf"] {
            #expect(!ComponentConfiguration.validReferences(schema: schema,
                value: input.updating(key, .string("other")), references: active))
        }
        #expect(AreaRulePolicy.inputIssue(input, schema: schema) == nil)
        #expect(AreaRulePolicy.inputIssue(input.updating("removed", .number(1)), schema: schema) != nil)
        let oversized = ComponentJSON.object(["text": .string(String(repeating: "书", count: 5500))])
        #expect(AreaRulePolicy.inputIssue(oversized, schema: schema) != nil)
        #expect(AreaRulePolicy.validName(String(repeating: "📖", count: 80)))
        #expect(!AreaRulePolicy.validName(String(repeating: "👩‍💻", count: 80)))
    }

    @Test func selectedInstallationOwnsTheTranslatedInputWithoutRewritingTheRule() throws {
        let suite = "aides.tests.rule-language." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("en", forKey: "aides.componentLanguage")
        let localization = DesktopLocalization(preferences: defaults)
        let binding = ComponentJSON.object(["installation": .string("chosen"), "entry": .string("source")])
        let input = ComponentJSON.object(["properties": .object(["filter": .object([
            "type": .string("string"), "title": .string("@l10n:filter.title"),
            "description": .string("@l10n:filter.description")
        ])])])
        let operation = ComponentJSON.object([
            "id": .string("list"), "name": .string("@l10n:list"), "input": input,
            "effects": .array([.string("read")]), "execution": .object(["url": .string("https://example.invalid/")])
        ])
        let item = ComponentJSON.object([
            "id": .string("chosen"),
            "connectors": .object(["source": .object(["operations": .array([operation])])]),
            "locales": .object([
                "en": .object(["list": .string("List"), "filter.title": .string("Filter"),
                               "filter.description": .string("Match titles")]),
                "zh-Hans": .object(["list": .string("列出"), "filter.title": .string("筛选")])
            ])
        ])
        let other = item.updating("id", .string("other")).updating("locales", .object([:]))
        #expect(AreaRuleSource(binding: binding, installations: [other]) == nil)
        let source = try #require(AreaRuleSource(binding: binding, installations: [other, item]))
        let selected = try #require(source.connector.items("operations").first)
        let schema = try #require(selected["input"])
        let draft = ComponentJSON.object(["filter": .string("@l10n:list")])
        let configuration = source.configuration(schema, value: .constant(draft))
        let field = try #require(configuration.schema["properties"]?["filter"])
        DesktopLocalization.$shared.withValue(localization) {
            for language in [AppLanguage.english, .simplifiedChinese, .english] {
                localization.language = language
                let zh = language == .simplifiedChinese
                #expect(configuration.copy.resolve(field.text("title")) == (zh ? "筛选" : "Filter"))
                #expect(configuration.copy.resolve(field.text("description")) == "Match titles")
                let option = source.option(selected)
                #expect(option.title == (zh ? "列出" : "List"))
                #expect(option.detail?.contains("https://example.invalid/") == true)
                #expect(option.detail?.contains(zh ? "读取" : "Read") == true)
                #expect(!option.title.contains("@l10n:") && option.detail?.contains("@l10n:") == false)
                #expect(configuration.value == draft && configuration.schema == input)
            }
        }
    }
}
#endif
