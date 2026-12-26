#if DEBUG
import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct FileSelectorAppearanceTests {
    @Test(arguments: [AppLanguage.english, .simplifiedChinese])
    func sortingRetainsTheAvailableChoices(_ language: AppLanguage) throws {
        let suite = "aides.file-sort." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        localization.language = language
        DesktopLocalization.$shared.withValue(localization) {
            let browser = LocationSortPicker.options(filesOnly: false)
            let page = LocationSortPicker.options(filesOnly: true)
            #expect(browser.map(\.value) == [.name, .kind, .size])
            #expect(page.map(\.value) == [.name, .size])
            #expect(browser.map(\.title) == (language == .english ? ["Name", "Kind", "Size"] : ["名称", "种类", "尺寸"]))
            #expect(page.map(\.title) == [browser[0].title, browser[2].title])
        }
    }
}
#endif
