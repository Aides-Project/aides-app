#if DEBUG
import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct DesktopLanguageTests {
    private let key = "aides.language"

    @Test func initialPreviewIsNotAChoiceAndSuccessfulActivationFreezesTheCurrentLanguage() throws {
        let name = "language.preview." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let welcome = DesktopLocalization(preferences: defaults, systemLanguages: ["en"])
        #expect(welcome.language == .english)
        #expect(defaults.object(forKey: key) == nil)
        let setup = DesktopLocalization(preferences: defaults, systemLanguages: ["en"])
        setup.workspaceActivated(systemLanguages: ["zh-SG", "en"])
        #expect(setup.language == .simplifiedChinese)
        setup.workspaceActivated(systemLanguages: ["en"])
        let reopened = DesktopLocalization(preferences: defaults, systemLanguages: ["en"])
        #expect(reopened.language == .simplifiedChinese)
        #expect(defaults.string(forKey: key) == "zh-Hans")
        defaults.removeObject(forKey: key)
        welcome.language = .english
        welcome.workspaceActivated(systemLanguages: ["zh-Hans"])
        #expect(defaults.string(forKey: key) == "en")
    }

    @Test func legacyAndMissingPreferencesAreResolvedOncePerDevice() throws {
        let name = "language.legacy." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("system", forKey: key)
        #expect(DesktopLocalization(preferences: defaults, systemLanguages: ["zh-CN"]).language == .simplifiedChinese)
        #expect(defaults.string(forKey: key) == "zh-Hans")
        #expect(DesktopLocalization(preferences: defaults, systemLanguages: ["en"]).language == .simplifiedChinese)
        for invalid in ["../en", "invalid-tag!", ""] {
            defaults.set(invalid, forKey: key)
            #expect(DesktopLocalization(preferences: defaults, systemLanguages: ["zh-CN"]).language == .english)
            #expect(defaults.string(forKey: key) == "en")
        }
        defaults.removeObject(forKey: key)
        let fallback = DesktopLocalization(preferences: defaults, systemLanguages: [])
        fallback.workspaceActivated(systemLanguages: ["not_a_tag!", "zh-CN"])
        #expect(defaults.string(forKey: key) == "en")
    }

    private func withCatalog(_ operation: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func table(_ tag: String, _ json: String) throws {
            try Data(json.utf8).write(to: root.appending(path: "Language.\(tag).json"))
        }
        try table("en", #"""
        {"name":"English","messages":{"a":"Value","current.time":"Current","current.item":"Current",
        "n":{"one":"[[1]] job for [[2]]","other":"[[1]] jobs for [[2]]"},
        "amount":{"one":"[[1]] item","other":"[[1]] items"},
        "pair":"[[1]] with [[2]]","broken":"[[1]] x [[2]]","Language":"Language"},
        "errors":{"Request [[1]] failed.":"Request [[1]] failed."}}
        """#)
        try table("zh", #"{"name":"中文","messages":{"a":"裸"},"errors":{}}"#)
        try table("zh-Hans", #"{"name":"简体中文","messages":{"a":"简"},"errors":{}}"#)
        try table("zh-Hant", #"{"name":"繁體中文","messages":{"Language":"語言"},"errors":{}}"#)
        try table("pt", #"""
        {"name":"Português","messages":{"Language":"Idioma","a":"Valor","pair":"[[2]] e [[1]]",
        "broken":"[[1]] + [[1]]","amount":"one","unknown":"unregistered",
        "current.time":"Atual","current.item":"Este"},
        "errors":{"Request [[1]] failed.":"Falhou [[1]]."}}
        """#)
        try table("pt-PT", #"{"name":"Português (Portugal)","messages":{"a":"Este valor"},"errors":{}}"#)
        try table("ar", #"""
        {"name":"العربية","messages":{"amount":{"zero":"Z [[1]]","one":"O [[1]]",
        "two":"T [[1]]","few":"F [[1]]","many":"M [[1]]","other":"X [[1]]"}},"errors":{}}
        """#)
        try table("ar-EG-u-nu-arab", #"{"name":"العربية (مصر)","messages":{},"errors":{}}"#)
        try table("fr", #"{"name":"Français","messages":{"a":"A","\u0061":"B"},"errors":{}}"#)
        try table("de", "{")
        for tag in ["system","es-us","root","und","en.$"] {
            try table(tag, #"{"name":"Wrong","messages":{},"errors":{}}"#)
        }
        try FileManager.default.createSymbolicLink(at: root.appending(path: "Language.it.json"),
                                                  withDestinationURL: root.appending(path: "Language.pt.json"))
        try AppLanguage.$catalog.withValue(DesktopLanguageCatalog(root: root)) { try operation(root) }
    }

    @Test func discoveryExactScriptAndPerEntryFallback() throws {
        try withCatalog { _ in
            #expect(Set(AppLanguage.allCases.map(\.rawValue)) == ["en","pt","pt-PT","zh","zh-Hant","zh-Hans","ar","ar-EG-u-nu-arab"])
            let hant = try #require(AppLanguage(rawValue: "zh-Hant"))
            for tag in ["zh-Hant", "zh-TW", "zh-HK", "zh-MO", "zh-Hant-CN"] {
                #expect(AppLanguage.systemLanguage(from: [tag, "zh-Hans"]) == hant)
            }
            #expect(L10n.lookup("a", language: hant) == "Value")
            #expect(L10n.lookup("Language", language: hant) == "語言")
            #expect(L10n.lookup("a", language: .simplifiedChinese) == "简")
            let portuguese = try #require(AppLanguage(rawValue: "pt"))
            let portugal = AppLanguage.systemLanguage(from: ["pt-PT"])
            #expect(portugal.rawValue == "pt-PT")
            #expect(AppLanguage.systemLanguage(from: ["pt-BR"]) == portuguese)
            #expect(L10n.lookup("a", language: portugal) == "Este valor")
            #expect(L10n.lookup("Language", language: portugal) == "Idioma")
            #expect(L10n.lookup("unknown", language: portuguese) == "unknown")
            #expect(LanguagePicker.options(in: portuguese).map(\.title).contains("Português (Portugal)"))
            #expect(L10n.text("Current", id: "current.time", language: portugal) == "Atual")
            #expect(L10n.text("Current", id: "current.item", language: portugal) == "Este")
            #expect(L10n.text("Current", id: "missing", language: portugal) == "Current")
        }
    }

    @Test func argumentsAreReorderedExactlyOnceAndErrorsAreBounded() throws {
        try withCatalog { _ in
            let pt = try #require(AppLanguage(rawValue: "pt"))
            let path = "[[1]]/α﹪\nfile%1$@"
            let name = "🧪 [[2]]"
            #expect(L10n.text("\(path) with \(name)", id: "pair", language: pt) == name + " e " + path)
            #expect(L10n.text("\(path) x \(name)", id: "broken", language: pt) == path + " x " + name)
            #expect(L10n.error("Request \(path) failed.", language: pt) == "Falhou \(path).")
            #expect(L10n.error("!Request \(path) failed.", language: pt) == "!Request \(path) failed.")
            #expect(L10n.error("current.time", language: pt) == "current.time")
            #expect(L10n.plural("amount", count: 0, language: pt) == "0 items")
            #expect(L10n.plural("n", count: 1, values: [path], language: pt) == "1 job for " + path)
            #expect(L10n.plural("n", count: Int.min, values: [path], language: pt) ==
                    Int.min.formatted(.number.locale(pt.locale)) + " jobs for " + path)
            let ar = try #require(AppLanguage(rawValue: "ar"))
            let region = try #require(AppLanguage(rawValue: "ar-EG-u-nu-arab"))
            #expect(region.locale.numberingSystem.identifier == "arab")
            #expect(region.locale.decimalSeparator == "٫")
            #expect((-12.5).formatted(.number.locale(region.locale)).contains("١٢٫٥"))
            #expect(ar.layoutDirection == .rightToLeft)
            #expect(pt.layoutDirection == .leftToRight)
            for (n, category) in [(0,"Z"), (1,"O"), (2,"T"), (3,"F"), (-11,"M"), (100,"X")] {
                #expect(L10n.plural("amount", count: n, language: ar) ==
                        category + " \u{2068}" + n.formatted(.number.locale(ar.locale)) + "\u{2069}")
            }
        }
    }

    @Test func installedChoicesMatchTheBuiltResourcesAndSurviveReopening() throws {
        let env = ProcessInfo.processInfo.environment
        let installed = try #require(DesktopResources.root)
        let root: URL
        if let path = env["AIDES_LANGUAGE_TEST_BUNDLE"] {
            root = try #require(DesktopResources.root(in: URL(fileURLWithPath: path)))
        } else {
            root = installed
        }
        let menu = AppLanguage.allCases
        let resources = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("Language.") && $0.hasSuffix(".json") }.sorted()
        #expect(resources == menu.map { "Language.\($0.rawValue).json" }.sorted())
        if let tag = env["AIDES_LANGUAGE_TEST_EXTRA"] {
            #expect(menu.contains { $0.rawValue == tag })
        }
        for file in resources {
            let data = try Data(contentsOf: root.appending(path: file))
            #expect(try Data(contentsOf: installed.appending(path: file)) == data)
        }
        let name = "language.package." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try AppLanguage.$catalog.withValue(DesktopLanguageCatalog(root: root)) {
            #expect(menu == AppLanguage.allCases)
            for selected in menu {
                defaults.removeObject(forKey: key)
                let first = DesktopLocalization(preferences: defaults, systemLanguages: [selected.rawValue])
                #expect(first.language == selected)
                first.workspaceActivated(systemLanguages: [selected.rawValue])
                let reopened = DesktopLocalization(preferences: defaults, systemLanguages: ["en"])
                try DesktopLocalization.$shared.withValue(reopened) {
                    #expect(reopened.language == selected)
                    let choices = LanguagePicker.options(in: selected)
                    #expect(choices.map(\.title) == menu.map(\.label))
                    #expect(SettingsPane.general.matches(selected.label))
                    #expect(SettingsPane.general.matches(L10n.text("Language")))
                    #expect(!SettingsPane.general.matches("System"))
                    let url = root.appending(path: "Language.\(selected.rawValue).json")
                    let table = try JSONDecoder().decode(ComponentJSON.self, from: Data(contentsOf: url))
                    #expect(table["name"]?.stringValue == selected.label)
                    print("Language", selected.rawValue, selected.label, L10n.text("Language"),
                          L10n.plural("account.connectionCount", count: 2), L10n.text("New Chat"))
                }
            }
        }
    }

    @Test func discoveryUsesTheSameCheckedSnapshotForAllReaders() throws {
        try withCatalog { root in
            let snapshot = AppLanguage.catalog
            let url = root.appending(path: "Language.pt.json")
            try Data(#"{"name":"Replacement","messages":{"a":"Other"},"errors":{}}"#.utf8).write(to: url)
            DispatchQueue.concurrentPerform(iterations: 20) { n in
                if n.isMultiple(of: 2) {
                    #expect(snapshot.tags.contains("pt"))
                } else {
                    #expect(snapshot.text("a", tag: "pt") == "Valor")
                    #expect(snapshot.name("pt") == "Português")
                }
            }
            #expect(DesktopLanguageCatalog(root: root).text("a", tag: "pt") == "Other")
        }
    }

    @Test func languageRemovalResetsOnlyTheMissingChoice() throws {
        try withCatalog { root in
            let suite = "language.removal." + UUID().uuidString
            let preferences = try #require(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            let choice = DesktopLocalization(preferences: preferences, systemLanguages: ["pt-PT"])
            choice.workspaceActivated(systemLanguages: ["pt-PT"])
            #expect(preferences.string(forKey: key) == "pt-PT")
            try FileManager.default.removeItem(at: root.appending(path: "Language.pt-PT.json"))
            AppLanguage.$catalog.withValue(DesktopLanguageCatalog(root: root)) {
                let reopened = DesktopLocalization(preferences: preferences, systemLanguages: ["zh-CN"])
                #expect(reopened.language == .english)
                #expect(preferences.string(forKey: key) == "en")
            }
        }
    }
}
#endif
