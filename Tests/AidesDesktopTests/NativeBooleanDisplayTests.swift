import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct NativeBooleanDisplayTests {
    private let tables: [String:ComponentJSON] = [
        "en":.object(["field.flag":.string("Stale")]),
        "zh-Hans":.object(["field.flag":.string("已过期")]),
        "zh-Hant":.object(["field.flag":.string("已過期")]),
        "fr":.object(["field.flag":.string("Périmé")])
    ]

    private func column(_ preferences: [String]?, version: Int? = 4,
                        messages: [String:ComponentJSON]? = nil) throws -> PageColumn {
        let node = ComponentJSON.object(["type":.string("text"),"fields":.array([.string("flag")])])
        let body = ComponentJSON.object(["title":.string("Widget"),"layout":.array([node])])
            .updating("presentationVersion",version.map { .number(Double($0)) })
        let page = try ComponentPage(body,tables:messages ?? tables,preferences:preferences)
        return PageColumn("flag",in:node,page:page)
    }

    @Test func usesMatchedComponentLanguageOnlyForBooleans() throws {
        for version in [3,4] {
            for (preferences,yes,no) in [(["zh-CN"],"是","否"),(["de","zh-Hans"],"是","否"),
                                         (["en"],"Yes","No"),(["zh-TW"],"Yes","No"),
                                         (["fr-CA"],"Yes","No"),(["de"],"Yes","No")] {
                let field = try column(preferences,version:version)
                #expect(field.display(.bool(true),locale:Locale(identifier:"en")) == yes)
                #expect(field.display(.bool(false),locale:Locale(identifier:"zh-Hans")) == no)
                for raw in ["true","false","Yes","No","@l10n:ui.bool.true"] {
                    #expect(field.display(.string(raw)) == raw)
                }
                #expect(field.display(.number(1)) == "1")
                #expect(field.display(.null) == "—")
            }
        }
        let englishOnly = try column(["zh-Hans"],messages:["en":.object([:])])
        #expect(englishOnly.display(.bool(true)) == "Yes")
        let regional = try column(["zh-SG"],messages:["en":.object([:]),"zh-SG":.object([:])])
        #expect(regional.display(.bool(false)) == "否")
    }

    @Test func explicitLabelsAndEnglishPerKeyFallbackWin() throws {
        let labels: [String:ComponentJSON] = [
            "en":.object(["ui.bool.true":.string("Stale"),"ui.bool.false":.string("Current")]),
            "zh-Hans":.object(["ui.bool.true":.string("过期")]),
            "fr":.object(["ui.bool.false":.string("À jour")])
        ]
        let chinese = try column(["zh-Hans"],messages:labels)
        #expect(chinese.display(.bool(true)) == "过期")
        #expect(chinese.display(.bool(false)) == "Current")
        let french = try column(["fr-CA"],messages:labels)
        #expect(french.display(.bool(true)) == "Stale")
        #expect(french.display(.bool(false)) == "À jour")
    }

    #if DEBUG
    @Test func switchingComponentLanguageKeepsLegacyRowsInAidesLanguage() throws {
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let settings = DesktopLocalization(preferences:preferences)
        try DesktopLocalization.$shared.withValue(settings) {
            let modern = try column(nil)
            let legacy = try [column(nil,version:nil),column(nil,version:2)]
            settings.language = .simplifiedChinese
            settings.componentLanguage = "en"
            #expect(modern.display(.bool(true)) == "Yes")
            #expect(legacy.allSatisfy { $0.display(.bool(true)) == "是" })
            settings.componentLanguage = "follow"
            #expect(modern.display(.bool(true)) == "是")
            settings.language = .english
            settings.componentLanguage = "zh-Hans"
            #expect(modern.display(.bool(false)) == "否")
            #expect(legacy.allSatisfy { $0.display(.bool(false)) == "No" })
        }
    }
    #endif
}
