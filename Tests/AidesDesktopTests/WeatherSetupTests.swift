#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct WeatherSetupTests {
    @Test func candidateNeedsAnInteractiveMacAndTheForecastOperation() {
        func issue(_ access: AppleAccess, session: AppleSession = .interactive, operations: [String] = ["forecast"],
                   local: Bool = false) -> AppleFailure? {
            let profile = WeatherSession.profile
            let status = AppleDeviceStatus(device: UUID(), capabilities: .init(os: "Fixture", version: "0.8.1",
                session: session, services: [.init(profile: profile, access: access, operations: operations)]))
            return AppleSourceAvailability.problem(status, profile: profile, actions: ["forecast"], local: local)
        }
        #expect(issue(.unknown) == nil)
        #expect(issue(.authorized) == nil)
        #expect(issue(.unknown, session: .locked) == .locked)
        #expect(issue(.unknown, session: .headless) == .headless)
        #expect(issue(.unknown, operations: []) == .unsupported)
        #expect(issue(.denied) == .unauthorized)
        #expect(issue(.restricted) == .unauthorized)
        #expect(issue(.notDetermined) == .unavailable)
        #expect(issue(.writeOnly) == .unavailable)
        #expect(issue(.unavailable) == .unavailable)
        #expect(issue(.unknown, local: true) == .unavailable)
    }

    @Test func noticesAreProviderSpecificAndBilingual() throws {
        let suite = "weather-setup-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: preferences)
        DesktopLocalization.$shared.withValue(settings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                settings.language = language
                let english = language == .english
                let message = AppleSourceAvailability.message(.unauthorized, profile: WeatherSession.profile, selecting: true)
                #expect(message.contains("WeatherKit"))
                #expect(message.contains(english ? "five minutes" : "五分钟"))
                #expect(WeatherSetup.requirements.contains(english ? "never switches" : "不会自动切换"))
                #expect(WeatherSetup.candidate.contains(english ? "checks access" : "核验"))
                #expect(WeatherSetup.separateSource.contains(english ? "separately" : "单独"))
                #expect(WeatherSetup.openMeteo.contains(english ? "noncommercial" : "非商业"))
                #expect(WeatherSetup.message(.busy)?.contains(english ? "limit" : "上限") == true)
                #expect(WeatherSetup.message(.offline) == nil)
            }
        }
    }

    @Test func onlyAnExplicitForecastEndpointGetsTheOpenMeteoNotice() {
        func matches(_ url: String, adapter: String = "http") -> Bool {
            let execution = ComponentJSON.object(["adapter": .string(adapter), "method": .string("GET"), "url": .string(url)])
            return WeatherSetup.usesOpenMeteo(.object(["operations": .array([
                .object(["id": .string("forecast"), "execution": execution])
            ])]))
        }
        #expect(matches("https://api.open-meteo.com/v1/forecast"))
        #expect(!matches("https://api.open-meteo.com.example.org/v1/forecast"))
        #expect(!matches("https://api.open-meteo.com/v1/forecast", adapter: "host"))
        #expect(!matches(""))
    }
}
#endif
