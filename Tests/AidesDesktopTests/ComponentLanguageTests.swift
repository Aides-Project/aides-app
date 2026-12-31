import AidesCore
import AppKit
import Foundation
import Observation
import Synchronization
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentLanguageTests {
    #if DEBUG
    @Test func upgradesIgnoreStaleOverridesAndKeepEachDevicesLanguageAfterRestart() throws {
        let suite = "aides-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let labels = ComponentCopy(tables: [
            "en": .object(["label": .string("Name"), "missing": .string("English"), "blank": .string("Empty")]),
            "zh-Hans": .object(["label": .string("名称"), "blank": .string(" ")]),
            "fr": .object(["label": .string("Nom"), "missing": .string("Français")])])
        for old in ["en", "follow", "fr", "zh-Hans"] {
            defaults.set(old, forKey: "aides.componentLanguage")
            let settings = DesktopLocalization(preferences: defaults)
            DesktopLocalization.$shared.withValue(settings) {
                settings.language = .simplifiedChinese
                #expect(ComponentCopy.preferred == ["zh-Hans"])
                #expect(labels.message("label") == "名称")
                #expect(labels.message("missing") == "English")
                #expect(labels.message("blank") == "Empty")
                settings.language = .english
            }
            let reopened = DesktopLocalization(preferences: defaults)
            DesktopLocalization.$shared.withValue(reopened) {
                #expect(reopened.language == .english)
                #expect(ComponentCopy.preferred == ["en"])
                #expect(labels.message("label") == "Name")
            }
            #expect(defaults.string(forKey: "aides.componentLanguage") == old)
        }
    }

    @Test func systemChangesDoNotRetargetTheChosenLanguageOrComponents() throws {
        let suite = "aides-display-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: defaults, systemLanguages: ["zh-SG"])
        DesktopLocalization.$shared.withValue(settings) {
            for language in AppLanguage.allCases {
                settings.language = language
                let changed = Mutex(0)
                withObservationTracking {
                    _ = L10n.text("Language")
                } onChange: {
                    changed.withLock { $0 += 1 }
                }
                withObservationTracking {
                    _ = ComponentCopy.preferred
                } onChange: {
                    changed.withLock { $0 += 1 }
                }
                NotificationCenter.default.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
                let count = changed.withLock { $0 }
                #expect(count == 0)
                #expect(settings.language == language)
            }
        }
    }

    @Test func aConcreteInterfaceChoiceNeverCrossesScriptsOrChangesProtocolValues() throws {
        let root = try #require(DesktopResources.root)
        let testRoot = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: testRoot) }
        for name in ["Language.en.json", "Language.zh-Hans.json"] {
            try FileManager.default.copyItem(at: root.appending(component: name), to: testRoot.appending(component: name))
        }
        let fixture = #"{"name":"繁體中文","messages":{"None":"無","Yes":"是","No":"否"},"errors":{}}"#
        try Data(fixture.utf8).write(to: testRoot.appending(component: "Language.zh-Hant.json"))
        let tables: [String: ComponentJSON] = [
            "en": .object(["title": .string("Ledger"), "note": .string("Note")]),
            "zh-Hant": .object(["title": .string("帳本")]),
            "zh-Hans": .object(["title": .string("账本"), "note": .string("简体")]),
            "zh": .object(["note": .string("不得作为繁体回退")])
        ]
        let key = "aides.language"
        try AppLanguage.$catalog.withValue(DesktopLanguageCatalog(root: testRoot)) {
            for tag in ["zh-TW", "zh-HK", "zh-MO", "zh-Hant", "zh-Hant-HK"] {
                let suite = UUID().uuidString
                let prefs = try #require(UserDefaults(suiteName: suite))
                defer { prefs.removePersistentDomain(forName: suite) }
                if tag == "zh-HK" { prefs.set("system", forKey: key) }
                let user = DesktopLocalization(preferences: prefs, systemLanguages: [tag, "zh-Hans"])
                if tag != "zh-HK" { #expect(prefs.object(forKey: key) == nil) }
                user.workspaceActivated(systemLanguages: [tag, "zh-Hans"])
                #expect(prefs.string(forKey: key) == "zh-Hant")
                #expect(user.language.label == "繁體中文")
                #expect(user.language.legacyCatalogTag == "en")
                let reopened = DesktopLocalization(preferences: prefs, systemLanguages: ["zh-CN"])
                #expect(reopened.language == user.language)
                DesktopLocalization.$shared.withValue(reopened) {
                    let copy = ComponentCopy(tables: tables)
                    #expect(copy.message("title") == "帳本")
                    #expect(copy.message("note") == "Note")
                    #expect(copy.controlLanguage == user.language)
                    #expect(copy.emptySelectionLabel == "無")
                    #expect(!ComponentCopy.prefersLegacyChinese)
                    let legacy = ComponentCopy.legacy(.object(["Ledger": .string("账本")]))
                    #expect(legacy.message("Ledger") == "Ledger")
                    let fallback = ComponentCopy(tables: tables.filter { $0.key != "zh-Hant" })
                    #expect(fallback.message("title") == "Ledger")
                    #expect(fallback.emptySelectionLabel == "None")
                    #expect(ComponentCopy(tables: [:]).controlLanguage == user.language)
                    reopened.language = .english
                    #expect(copy.message("title") == "Ledger")
                }
                let next = DesktopLocalization(preferences: prefs, systemLanguages: ["zh-TW"])
                #expect(next.language == .english)
            }
            for tag in ["zh-CN", "zh-SG"] {
                let selection = AppLanguage.systemLanguage(from: [tag, "zh-Hant"])
                #expect(selection == .simplifiedChinese)
                #expect(selection.legacyCatalogTag == "zh")
            }
            #expect(AppLanguage.systemLanguage(from: ["de", "zh-Hans"]) == .english)
        }
    }

    @Test func explicitNumericExtensionsAndUnmodifiedItineraryExample() throws {
        for tag in ["ar-EG-u-nu-arab", "ar-AE-u-nu-latn"] {
            #expect(ComponentLanguage.order([tag]).first == tag)
        }
        let date = "ee1f88815135ff3a4f99 2026-12-23 08:00 America/New_York"
        let area = "25% [[1]] サンプル"
        #expect(TravelRequestExample.text(date, area: area, language: .english) ==
                "Add travel event \(date) to \(area) calendar")
        #expect(TravelRequestExample.text(date, area: area, language: .simplifiedChinese) ==
                "将行程 \(date) 添加到「\(area)」日历")
        for language in AppLanguage.allCases {
            let example = TravelRequestExample.text(date, area: area, language: language)
            #expect(example.contains(date) && example.contains(area))
        }
    }

    @Test func componentLabelsFollowHostAndKeepRegionalDatesAndCurrency() throws {
        let suite = "aides-display-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: defaults)
        let content = try JSONDecoder().decode(ComponentJSON.self, from: Data(#"""
        {"title":"Test","presentationVersion":3,"layout":[
          {"type":"table","fields":["updated","amount"],"columns":{
            "updated":{"label":"@l10n:library.updated","format":"dateTime","timeZone":"local"},
            "amount":{"label":"Amount","format":"currency","currency":"AUD"}}}
        ]}
        """#.utf8))
        let tables: [String: ComponentJSON] = [
            "en": .object(["library.updated": .string("Updated")]),
            "zh-Hans": .object(["library.updated": .string("更新日期")]),
            "fr": .object(["library.updated": .string("Mis à jour")])]
        let raw = "2026-12-23T08:00:00Z"
        let stamp = try Date(raw, strategy: .iso8601)
        try DesktopLocalization.$shared.withValue(settings) {
            let page = try ComponentPage(content, tables: tables)
            let node = try #require(page.controls.first)
            for language in AppLanguage.allCases {
                settings.language = language
                let expected = DateFormatter()
                expected.locale = L10n.locale
                expected.dateStyle = .medium
                expected.timeStyle = .short
                let date = PageColumn("updated", in: node, page: page)
                let match = ComponentLanguage.order([language.rawValue]).first { tables[$0] != nil }
                let label = match.flatMap { tables[$0]?["library.updated"]?.stringValue }
                #expect(date.label == label)
                #expect(date.display(.string(raw)) == expected.string(from: stamp))
                let amount = PageColumn("amount", in: node, page: page)
                let money = Decimal(12.5).formatted(Decimal.FormatStyle(locale: language.locale).precision(.fractionLength(2)))
                #expect(amount.display(.string("12.50")) == "AUD " + money)
                let arabic = Locale(components: .init(identifier: "ar-EG-u-nu-arab"))
                #expect(amount.display(.string("12.50"), locale: arabic) == "AUD ١٢٫٥٠")
                #expect(amount.display(.string("1234567.445"), locale: Locale(identifier: "en-IN")) == "AUD 12,34,567.45")
                let max = "1234567890123456789012345678.907"
                #expect(amount.display(.string(max), locale: Locale(identifier: "en-US")) ==
                        "AUD 1,234,567,890,123,456,789,012,345,678.91")
                var controlTables: [String: ComponentJSON] = ["en": .object(["library.updated": .string("Updated")])]
                controlTables[language.rawValue] = .object(["library.updated": .string("Updated")])
                let copy = ComponentCopy(tables: controlTables)
                #expect(copy.controlLanguage == language)
                #expect(copy.emptySelectionLabel == L10n.lookup("None", language: language))
                let localized = try ComponentPage(content, tables: copy.tables)
                let flag = PageColumn("active", in: node, page: localized)
                #expect(flag.display(.bool(true)) == L10n.lookup("Yes", language: language))
                #expect(flag.display(.bool(false)) == L10n.lookup("No", language: language))
                #expect(amount.display(.string("12.50"), locale: Locale(identifier: "fr_FR")) == "AUD 12,50")
            }
        }
    }
    #endif

    @Test func matchingAndIsolation() throws {
        let table: [String:ComponentJSON] = [
            "en":.object(["name":.string("Ledger"),"empty":.string("Nothing here")]),
            "fr":.object(["name":.string("Registre")]),
            "zh-Hans":.object(["name":.string("账本")]),
            "zh-Hant":.object(["name":.string("帳本")]),
            "ar":.object(["name":.string("دفتر")])]
        let a = ComponentCopy(tables:table,preferences:["fr-CA"])
        let b = ComponentCopy(tables:table,preferences:["zh-Hant-HK"])
        #expect(a.resolve("@l10n:name") == "Registre")
        #expect(a.resolve("@l10n:empty") == "Nothing here")
        #expect(b.resolve("@l10n:name") == "帳本")
        #expect(b.resolve("name") == "name")
        #expect(ComponentCopy(tables:table,preferences:["de","zh-CN"]).message("name") == "账本")
        #expect(ComponentCopy(tables:table,preferences:["ar"]).direction == .rightToLeft)
        #expect(ComponentCopy(tables:table.filter { $0.key != "zh-Hant" },preferences:["zh-TW"]).message("name") == "Ledger")
        #expect(ComponentCopy(tables:table,preferences:["ja"]).message("name") == "Ledger")
        #expect(ComponentLanguage.plural(2,tag:"ar") == "two")
        #expect(ComponentLanguage.plural(5,tag:"ru") == "many")
        let legacy = try ComponentPage(.object(["title":.string("Hello"),"layout":.array([.object(["type":.string("text")])]),
            "presentationVersion":.number(2),"translations":.object(["Hello":.string("你好")])]),preferences:["zh-CN"])
        #expect(legacy.title == "你好")
        #expect(legacy.localize("Goodbye") == "Goodbye")
    }

    @Test func separateClientLanguagesPreserveBindingsApprovalSourcesAndForms() async throws {
        let area = UUID()
        let en = ComponentJSON.object(["view.demo.name":.string("Demo"),"widget.total.name":.string("Total")])
        let fr = ComponentJSON.object(["view.demo.name":.string("Exemple"),"widget.total.name":.string("Somme")])
        let zh = ComponentJSON.object(["view.demo.name":.string("演示"),"widget.total.name":.string("合计")])
        let item = ComponentJSON.object(["id":.string("demo"),"languages":.array([.string("en"),.string("fr"),.string("zh-Hans")]),
            "locales":.object(["en":en,"fr":fr,"zh-Hans":zh]),"presentations":.object(["view.demo":.number(3),"widget.total":.number(3)])])
        let view = ComponentJSON.object(["id":.string("view"),"entry":.string("demo"),"kind":.string("view"),
            "area":.string(area.uuidString),"installation":.string("demo"),"enabled":.bool(true),"version":.number(1)])
        let widget = view.updating("id",.string("widget")).updating("entry",.string("total")).updating("kind",.string("widget"))
        var calls = 0
        func client(_ language:String) -> ComponentClient {
            let client = ComponentClient(area:area) { fields in
                calls += 1
                #expect(fields["action"] == .string("catalog"))
                return .object(["revision":.number(1),"installations":.array([item]),"bindings":.array([view,widget])])
            }
            client.componentPreferences = [language]
            return client
        }
        let a = client("en"), b = client("fr-CA")
        await a.refresh()
        await b.refresh()
        #expect(a.destinations().first?.name == "Demo")
        #expect(b.destinations().first?.name == "Exemple")
        #expect(b.destinations("widget").first?.name == "Somme")
        #expect(a.pagePresentation(view).label == b.pagePresentation(view).label)
        #expect(b.installations.first?.strings("languages") == ["en", "fr", "zh-Hans"])
        let epoch = b.epoch
        var form = ComponentActionForm()
        form.fields = .object(["body":.string("@l10n:view.demo.name")])
        let input = ComponentJSON.object(["input":.object(["body":.string("$state.body")])])
        b.componentPreferences = ["en"]
        #expect(b.destinations().first?.name == "Demo")
        #if DEBUG
        // Return both clients to live host preferences. The same cached package
        // must render independently, with no catalog reload or action dispatch.
        a.componentPreferences = nil
        b.componentPreferences = nil
        let first = UUID().uuidString, second = UUID().uuidString
        let firstPrefs = try #require(UserDefaults(suiteName: first))
        let secondPrefs = try #require(UserDefaults(suiteName: second))
        defer {
            firstPrefs.removePersistentDomain(forName: first)
            secondPrefs.removePersistentDomain(forName: second)
        }
        let local = DesktopLocalization(preferences: firstPrefs)
        let peer = DesktopLocalization(preferences: secondPrefs)
        local.language = .english
        peer.language = .simplifiedChinese
        let definition = ComponentJSON.object(["id":.string("demo")])
        func check(_ client: ComponentClient, on device: DesktopLocalization, title: String, total: String) {
            DesktopLocalization.$shared.withValue(device) {
                #expect(client.destinations().first?.name == title)
                #expect(client.destinations("widget").first?.name == total)
                #expect(client.installations.first?.displayName("view", definition) == title)
                #expect(client.entryTitle(view.updating("name", .string("Mine"))) == "Mine")
            }
        }
        check(a, on: local, title: "Demo", total: "Total")
        check(b, on: peer, title: "演示", total: "合计")
        local.language = .simplifiedChinese
        peer.language = .english
        check(a, on: local, title: "演示", total: "合计")
        check(b, on: peer, title: "Demo", total: "Total")
        #endif
        #expect(b.epoch == epoch && b.bindings == a.bindings && calls == 2)
        #expect(try ComponentPage.parameters(input,state:form.fields,row:.null) == form.fields)
    }

    @Test func catalogCacheHonorsInstallationsAndGenerations() async throws {
        let area = UUID()
        var calls = 0
        let client = ComponentClient(area: area) { payload in
            calls += 1
            #expect(payload["action"] == .string("catalog"))
            let stamp = calls < 3 ? "v1" : "v2"
            var item: [String:ComponentJSON] = ["id":.string("pkg"),"generation":.string(stamp),"localeStamp":.string(stamp),
                "languages":.array([.string("en"),.string("fr")])]
            if calls == 1 {
                item["locales"] = .object(["en":.object(["view.demo.name":.string("Demo")])])
            } else { #expect(payload["knownLocales"]?["pkg"] == .string("v1")) }
            return .object(["revision":.number(1),"installations":.array([.object(item)])])
        }
        await client.refresh()
        let current = client.epoch
        #expect(client.installations.first?.strings("languages") == ["en", "fr"])
        await client.refresh(force:true)
        #expect(client.installations.first?["locales"] != nil)
        #expect(client.epoch == current)
        let custom = ComponentJSON.object(["installation":.string("pkg"),"kind":.string("view"),"entry":.string("demo"),"name":.string("Mine")])
        #expect(client.entryTitle(custom) == "Mine")
        #expect(client.entryTitle(custom.updating("name",nil)) == "Demo")
        await client.refresh(force:true)
        #expect(client.installations.first?["locales"] == nil)
        client.invalidate()
        #expect(client.installations.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_LOCALE_FIXTURES"] != nil))
    func nativePreviewMatrix() throws {
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_LOCALE_FIXTURES"]))
        let fm = FileManager.default
        let images = root.appending(path:"images")
        try fm.createDirectory(at:images,withIntermediateDirectories:true)
        let fixtureURL = root.appending(path:"sample.json")
        let row: ComponentJSON = .object(["title":.string("Original title"),"name":.string("Report.md"),"number":.number(42),
            "date":.string("2026-12-18"),"author":.string("Sample"),"category":.string("food"),"amount":.number(15)])
        let sample: ComponentJSON = .object(["items":.array([row]), "total":.number(2),"sum":.number(42)])
        let samples = Dictionary(uniqueKeysWithValues:["rows","balance","week","pulls","documents","list","history"].map { ($0, sample) })
        try JSONEncoder().encode(samples).write(to:fixtureURL)
        var count = 0
        for id in ["calendar","finance","github","library","terminal","third","template","observations"] {
            let folder = root.appending(path:"preview/" + id)
            for group in ["views","widgets"] {
                let paths = try? fm.contentsOfDirectory(at:folder.appending(path:group),includingPropertiesForKeys:nil)
                for file in paths ?? [] where file.pathExtension == "json" {
                    var titles = [String]()
                    for lang in (id == "third" ? ["en","zh-Hans","fr-CA"] : ["en","zh-Hans"]) {
                        for state in ["normal","empty","error","denied"] {
                            let args = ["--component-preview",file.path,"--component-language",lang,"--state",state,"--fixture",fixtureURL.path]
                            let preview = try ComponentPreview.Fixture(arguments:args)
                            let page = preview.page
                            #expect(!page.title.contains("@l10n:"))
                            if state == "normal" { titles.append(page.title) }
                            if id == "third" && lang == "fr-CA" {
                                #expect(["Calendrier","Sept jours"].contains(page.title))
                                #expect(page.emptyMessage == page.copy.tables["en"]?[group == "views" ? "calendar.empty":"agenda.empty"]?.stringValue)
                            }
                            if id == "finance" && group == "widgets" {
                                let column = PageColumn("total",in:page.controls[1],page:page)
                                #expect(column.display(.number(1)) == (lang == "en" ? "1 transaction" : "1 笔交易"))
                                #expect(column.display(.number(2)) == (lang == "en" ? "2 transactions" : "2 笔交易"))
                            }
                            let view = NSHostingView(rootView: ComponentPreview(arguments:args).previewContent
                                .frame(width:700).environment(\.colorScheme,.light).background(Color.white))
                            let window = NSWindow(contentRect: NSRect(origin:.zero,size:view.fittingSize),
                                                  styleMask:.borderless,backing:.buffered,defer:false)
                            window.isReleasedWhenClosed = false
                            window.contentView = view
                            view.layoutSubtreeIfNeeded()
                            let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                            view.cacheDisplay(in:view.bounds,to:image)
                            let png = try #require(image.representation(using:.png,properties:[:]))
                            #expect(image.pixelsHigh > 50)
                            window.close()
                            try png.write(to:images.appending(path:"\(id)-\(file.lastPathComponent)-\(lang)-\(state).png"))
                            count += 1
                        }
                    }
                    if id != "observations" { #expect(titles.count == Set(titles).count) }
                    print("Preview", id, file.lastPathComponent, titles)
                }
            }
        }
        #expect(count >= 96)
        print("Preview renders",count)
    }
}
