#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AreaDataReviewTextTests {
    @Test func confirmationSeparatesHostAreaDatasetAndManagerInBothLanguages() throws {
        let suite = "aides.tests.collection-review." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: settings)
        let dataset = ComponentJSON.object(["id": .string("dataset-id"), "name": .string("Archive\nSource")])
        let manager = ComponentJSON.object([
            "manifest": .object(["name": .string("Calendar"), "version": .string("1.3.0")]),
            "source": .string("github"), "official": .bool(true),
            "repository": .string("example/calendar"), "id": .string("installation-id")
        ])
        DesktopLocalization.$shared.withValue(localization) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                localization.language = language
                let lines = AreaDataReview.target(area: "Work", dataset: dataset, host: "Studio")
                    + AreaDataReview.manager(manager)
                let expected = ["Studio", "Work", "Archive Source", "dataset-id", "Calendar",
                                "1.3.0", language == .english ? "Official" : "官方", "example/calendar", "installation-id"]
                #expect(lines.count == expected.count)
                for (line, value) in zip(lines, expected) {
                    #expect(line.hasSuffix(value))
                    #expect(!line.contains(" · ") && !line.contains("\n"))
                }
                #expect(lines.first == (language == .english ? "Workspace host: Studio" : "工作区主机：Studio"))
            }
        }
    }
}
#endif
