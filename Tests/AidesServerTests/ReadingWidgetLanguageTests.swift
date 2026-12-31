import AidesCore
@testable import AidesServer
import Testing

struct ReadingWidgetLanguageTests {
    @Test func localizedLabelsHaveIndependentFallbackWithoutChangingTheEntry() {
        let tables: [String: ComponentJSON] = [
            "locales/en.json": .object(["component.name": .string("Books"), "widget.current.name": .string("Current")]),
            "locales/zh.json": .object(["component.name": .string("书架"), "widget.current.name": .string("正在读")]),
            "locales/zh-Hans.json": .object(["component.name": .string("图书")]),
            "locales/zh-Hant.json": .object(["component.name": .string("圖書")]),
            "locales/fr.json": .object(["widget.current.name": .string("Lecture en cours")]),
            "locales/../fr.json": .object(["component.name": .string("path")])
        ]
        func labels(_ tag: String?) -> [String?] {
            let pair = ChatReadingWidget.labels(tables, locale: tag, entry: "current")
            return [pair.component, pair.widget]
        }
        for tag in ["zh-TW", "zh-HK", "zh-Hant", "zh-Hant-HK", "zh-Hant-CN"] {
            #expect(labels(tag) == ["圖書", "Current"])
        }
        for tag in ["zh-Hans", "zh-CN", "zh-SG", "zh-Hans-TW"] {
            #expect(labels(tag) == ["图书", "正在读"])
        }
        #expect(labels("fr-CA") == ["Books", "Lecture en cours"])
        for tag in [nil, "en", "de", "../fr", "zh/../fr", String(repeating: "a", count: 221)] {
            #expect(labels(tag) == ["Books", "Current"])
        }
        #expect(ChatReadingWidget.labels(tables, locale: "fr", entry: "another").widget == nil)
    }
}
