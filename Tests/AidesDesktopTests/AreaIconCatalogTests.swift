import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AreaIconCatalogTests {
    @Test func catalogIsUniqueAndAvailable() throws {
        let all = AreaIconCatalog.entries.map(\.id)
        let available = AreaIconCatalog.available
        #expect(Set(all).count == all.count)
        #expect(AreaIcon.pairedSymbols.isSubset(of: Set(all)))
        #expect((300...500).contains(available.count))
        #expect((12...16).contains(AreaTint.allCases.count))
        for category in AreaIconCategory.allCases where category != .all {
            #expect(available.contains { $0.category == category })
        }
        let unknown = try #require(AreaIcon(rawValue: "unknown.future.symbol"))
        #expect(unknown.displaySymbol == "folder")
        #expect(unknown.rawValue == "unknown.future.symbol")
    }

    @Test func areaGlyphAndCheckmarkContrast() {
        for dark in [false, true] {
            for accent in [DesktopPalette.RGB(1, 0.87, 0), .init(0.1, 0.14, 0.85), .init(0.1, 0.8, 0.1)] {
                let palette = DesktopPalette(accent: accent, dark: dark)
                for tint in AreaTint.allCases {
                    let glyph = palette.areaIcon(tint)
                    #expect(glyph.contrast(with: palette.selection.fill) >= 3)
                    #expect(glyph.contrast(with: palette.surface) >= 3)
                    #expect(palette.areaCheckmark(tint).contrast(with: palette.areaSwatch(tint)) >= 3)
                }
            }
        }
    }

    @Test func searchUsesBothLanguagesAndRetainsTheActiveCategory() {
        func search(_ term: String, _ category: AreaIconCategory = .all) -> [String] {
            AreaIconCatalog.results(category: category, search: term, recent: "").map { $0.id.rawValue }
        }
        let finance = search(" 理财 ", .finance)
        #expect(finance.contains("wallet.bifold"))
        #expect(finance.contains("chart.bar"))
        #expect(finance.contains("building.columns.circle"))
        #expect(search("理财", .work).isEmpty)
        #expect(search("银行").contains("building.columns.circle"))
        #expect(search("WALLET").contains("wallet.bifold"))
        #expect(search("chart.bar").contains("chart.bar"))
        #expect(search("BIKE").contains("bicycle"))
        #expect(search("自行车").contains("bicycle"))
        #expect(search("???").isEmpty)
    }

    #if DEBUG
    @Test func anAdditionalResourceCanNameAndFindIconsWithoutChangingTheirIdentity() throws {
        let files = FileManager.default
        let source = try #require(DesktopResources.root)
        let root = files.temporaryDirectory.appending(component: UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        for name in ["Language.en.json", "Language.zh-Hans.json"] {
            try files.copyItem(at: source.appending(component: name), to: root.appending(component: name))
        }
        let fixture: [String: Any] = [
            "name": "Deutsch",
            "messages": ["areaIcon.name.folder": "Ordner", "areaIcon.keywords.folder": "Verzeichnis"],
            "errors": [String: String]()
        ]
        try JSONSerialization.data(withJSONObject: fixture).write(to: root.appending(component: "Language.de.json"))
        let suite = "aides.tests.icons." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        let first = try #require(AreaIconCatalog.available.first { $0.id == .folder })
        try AppLanguage.$catalog.withValue(DesktopLanguageCatalog(root: root)) {
            DesktopLocalization.$shared.withValue(localization) {
                localization.language = AppLanguage.match(["de"])
                #expect(first.label == "Ordner")
                localization.language = .simplifiedChinese
                #expect(first.label == "文件夹")
                localization.language = .english
                #expect(first.label == "Folder")
            }
            for query in ["Ordner", "Verzeichnis", "documents", "文件夹", "目录"] {
                let hits = AreaIconCatalog.results(category: .work, search: query, recent: "")
                #expect(hits.contains { $0.id == .folder })
            }
            #expect(!AreaIconCatalog.hasMatch(in: .travel, search: "Verzeichnis"))
            let book = try #require(AreaIconCatalog.available.first { $0.id == .book })
            DesktopLocalization.$shared.withValue(localization) {
                localization.language = AppLanguage.match(["de"])
                #expect(book.label == "Book")
            }
        }
    }
    #endif

    @Test func browsingDoesNotMutateRecentsAndSavedChoicesAreUnique() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = AreaIconCatalog.recentKey
        let stale = "chart.bar,chart.bar,not.available,book,folder"
        defaults.set(stale, forKey: key)
        let list = AreaIconCatalog.results(category: .all, search: "", recent: stale).map(\.id)
        #expect(list.prefix(3) == [.chart, .book, .folder])
        #expect(list.count == Set(list).count)
        #expect(defaults.string(forKey: key) == stale)
        AreaIconCatalog.record(.book, defaults: defaults)
        AreaIconCatalog.record(.wallet, defaults: defaults)
        #expect(defaults.string(forKey: key) == "wallet.bifold,book,chart.bar,not.available,folder")
    }
}
