import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleDesktopAdaptersTests {
    @Test func registersEachTrustedAdapterOnce() throws {
        let services = AppleDesktopAdapters.make()
        let profiles = services.map(\.profile)
        #expect(profiles.count == Set(profiles).count)
        #expect(Set(profiles).isSubset(of: Set(AppleRoute.all.map(\.profile))))
        let expected: [String: any AppleServiceAdapter.Type] = [
            "apple.calendar": AppleCalendarAdapter.self,
            "apple.reminders": AppleRemindersAdapter.self,
            "apple.contacts": AppleContactsAdapter.self,
            "apple.dictionary": AppleDictionaryAdapter.self,
            "apple.translation": AppleTranslationAdapter.self,
            "apple.weather": AppleWeatherAdapter.self,
            "apple.files": AppleFilesAdapter.self
        ]
        for (profile, adapter) in expected {
            let service = try #require(services.first { $0.profile == profile })
            #expect(type(of: service) == adapter)
        }
    }
}
