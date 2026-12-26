#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentSetupAppearanceTests {
    @Test func activeSetupUsesCurrentAppLanguageWithoutChangingIdentity() throws {
        let suite = "aides.setup-language." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        try DesktopLocalization.$shared.withValue(localization) {
            let id = UUID(), generation = UUID(), device = UUID()
            let first = ComponentJSON.object([
                "id": .string(id.uuidString), "generation": .string(generation.uuidString),
                "manifest": .object(["name": .string("Fallback")]),
                "locales": .object([
                    "en": .object(["component.name": .string("Weather")]),
                    "zh-Hans": .object(["component.name": .string("天气")])
                ])
            ])
            let second = first.updating("id", .string(UUID().uuidString))
                .updating("locales", .object(["en": .object(["component.name": .string("天气")])]))
            localization.language = .english
            let target = try #require(ComponentSetupTarget(first, device: device, reset: 1, alternatives: [first, second]))
            #expect(target.name == "Weather")
            #expect(target.disambiguation == nil)
            localization.language = .simplifiedChinese
            #expect(target.name == "天气")
            #expect(target.disambiguation?.isEmpty == false)
            #expect(target.matches(first))
            #expect(!target.matches(second))
            #expect(target == ComponentSetupTarget(first, device: device, reset: 1, alternatives: [first, second]))
            localization.language = .english
            #expect(target.disambiguation == nil)
        }
    }
}
#endif
