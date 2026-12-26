#if DEBUG
import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct AreaRuleSourceTests {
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
                #expect(source.label(selected, compact: true) == (zh ? "列出" : "List"))
                #expect(source.label(selected).contains("https://example.invalid/"))
                #expect(!source.label(selected).contains("@l10n:"))
                #expect(configuration.value == draft && configuration.schema == input)
            }
        }
    }
}
#endif
