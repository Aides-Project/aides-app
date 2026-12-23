import AidesCore
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentLanguageTests {
    @Test func appAndComponentPreferencesAreIndependent() throws {
        let suite = "aides-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let settings = DesktopLocalization(preferences:defaults)
        let system = ["zh-Hant-HK","fr-CA","en"]
        settings.language = .simplifiedChinese
        #expect(ComponentCopy.preferred(in:settings,system:system) == ["en"])
        settings.componentLanguage = "follow"
        #expect(ComponentCopy.preferred(in:settings,system:system) == ["zh-Hans"])
        settings.language = .system
        #expect(ComponentCopy.preferred(in:settings,system:system) == system)
        settings.componentLanguage = "fr-CA"
        settings.language = .english
        let reopened = DesktopLocalization(preferences:defaults)
        #expect(ComponentCopy.preferred(in:reopened,system:system) == ["fr-CA"])
        #expect(reopened.language == .english)
    }

    #if DEBUG
    @Test func componentLabelsChangeIndependentlyOfHostDatesAndCurrency() throws {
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
                for (tag, label) in [("zh-Hans","更新日期"), ("en","Updated"), ("fr","Mis à jour")] {
                    settings.componentLanguage = tag
                    let date = PageColumn("updated", in: node, page: page)
                    #expect(date.label == label)
                    #expect(date.display(.string(raw)) == expected.string(from: stamp))
                    let amount = PageColumn("amount", in: node, page: page)
                    #expect(amount.display(.string("12.50")) == "AUD 12" + (L10n.locale.decimalSeparator ?? ".") + "50")
                    #expect(amount.display(.string("12.50"), locale: Locale(identifier: "fr_FR")) == "AUD 12,50")
                }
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
        let item = ComponentJSON.object(["id":.string("demo"),"languages":.array([.string("en"),.string("fr")]),
            "locales":.object(["en":en,"fr":fr]),"presentations":.object(["view.demo":.number(3),"widget.total":.number(3)])])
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
        #expect(ComponentLanguagePicker.available(b.installations) == ["fr"])
        let epoch = b.epoch
        var form = ComponentActionForm()
        form.fields = .object(["body":.string("@l10n:view.demo.name")])
        let input = ComponentJSON.object(["input":.object(["body":.string("$state.body")])])
        b.componentPreferences = ["en"]
        #expect(b.destinations().first?.name == "Demo")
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
        #expect(ComponentLanguagePicker.available(client.installations) == ["fr"])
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
