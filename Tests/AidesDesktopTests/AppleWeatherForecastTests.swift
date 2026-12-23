import AidesCore
import Foundation
import Testing
import WeatherKit
@testable import AidesDesktop

enum WeatherFixture {
    typealias Report = AppleWeatherForecast
    static let now = ISO8601DateFormatter().date(from: "2026-11-01T05:00:00Z")!
    static let place = AppleWeatherPlace(latitude: 40.7, longitude: -74, zone: "America/New_York", fahrenheit: true)!
    static let alert = Report.Alert(summary: "Flood watch\n  Until 09:00 — 请留意", source: "Test Meteorological Agency",
                                    details: URL(string: "https://weatherkit.apple.com/alerts?id=test")!,
                                    region: "Test", severity: .severe)
    static let credit = Report.Credit(name: "Apple Weather", legal: URL(string: "https://weather-data.apple.com/legal")!,
                                      dark: URL(string: "https://weatherkit.apple.com/dark")!,
                                      light: URL(string: "https://weatherkit.apple.com/light")!)

    static func report(place: AppleWeatherPlace = place, now: Date = now, lifetime: Double = 3600,
                       credit: Report.Credit = credit, alerts: [Report.Alert] = [alert],
                       availability: WeatherAvailability.AvailabilityKind = .available,
                       humidity: Double = 0.65) throws -> Report {
        func reading(_ date: Date) -> Report.Observation {
            .init(date: date, temperature: .init(value: 0, unit: .celsius), feels: .init(value: -5, unit: .celsius),
                  humidity: humidity, uv: 3, speed: .init(value: 5, unit: .metersPerSecond),
                  direction: .init(value: .pi, unit: .radians), visibility: .init(value: 9000, unit: .meters),
                  condition: .cloudy)
        }
        let day = Report.Day(date: now, low: .init(value: -10, unit: .celsius), high: .init(value: 10, unit: .celsius),
                             chance: 0.5, uv: 4, speed: .init(value: 10, unit: .metersPerSecond),
                             direction: .init(value: 90, unit: .degrees), condition: .cloudy,
                             sunrise: nil, sunset: now.addingTimeInterval(1_800))
        return try Report(
            place: place, now: now, updated: now.addingTimeInterval(-20), expires: now.addingTimeInterval(lifetime),
            credit: credit, current: reading(now), rainRate: .init(value: 0.000002, unit: .kilometersPerHour),
            hours: (0..<26).map { (reading(now.addingTimeInterval(Double($0) * 3600)), 0.4) },
            days: Array(repeating: day, count: 12), availability: availability, alerts: alerts)
    }
}

struct AppleWeatherForecastTests {
    @Test func coordinatesAndExplicitZone() {
        #expect(AppleWeatherPlace(latitude: 90, longitude: -180, zone: "Asia/Shanghai", fahrenheit: false) != nil)
        #expect(AppleWeatherPlace(latitude: -91, longitude: 0, zone: "Asia/Shanghai", fahrenheit: false) == nil)
        #expect(AppleWeatherPlace(latitude: 0, longitude: .nan, zone: "Asia/Shanghai", fahrenheit: false) == nil)
        #expect(AppleWeatherPlace(latitude: 0, longitude: 181, zone: "Asia/Shanghai", fahrenheit: false) == nil)
        #expect(AppleWeatherPlace(latitude: 0, longitude: 0, zone: "Unknown", fahrenheit: false) == nil)
    }

    @Test func unitsDSTAndRegionalGaps() throws {
        let report = try WeatherFixture.report()
        let result = report.value(cached: false)
        #expect(report.expiry == WeatherFixture.now.addingTimeInterval(300))
        #expect(result["unit"] == .string("°F"))
        #expect(result["provider"] == .string("apple.weather"))
        #expect(result["temp"] == .number(32))
        #expect(result["feels"] == .number(23))
        #expect(result["wind"] == .number(18))
        #expect(result["rainRate"] == .number(2))
        #expect(result["direction"] == .number(180))
        #expect(result["visibility"] == .number(9))
        #expect(result["humidity"] == .number(65))
        #expect(result["uv"] == .number(3))
        #expect(result["chance"] == nil)
        #expect(result["latitude"] == nil && result["longitude"] == nil)
        let hours = try #require(result["hourly"]?.arrayValue)
        #expect(hours.count == 24)
        #expect(hours[0]["time"] == .string("2026-11-01T01:00:00-04:00"))
        #expect(hours[1]["time"] == .string("2026-11-01T01:00:00-05:00"))
        #expect(hours[0]["chance"] == .number(40))
        let days = try #require(result["daily"]?.arrayValue)
        #expect(days.count == 10)
        #expect(days[0]["day"] == .string("2026-11-01"))
        #expect(days[0]["low"] == .number(14))
        #expect(days[0]["high"] == .number(50))
        #expect(days[0]["sunrise"] == nil)
        #expect(days[0]["sunset"] == .string("2026-11-01T01:30:00-04:00"))
        let celsius = try #require(AppleWeatherPlace(latitude: 30, longitude: 120, zone: "Asia/Shanghai", fahrenheit: false))
        let secondary = try WeatherFixture.report(place: celsius, lifetime: 30, alerts: [], availability: .unsupported)
        #expect(secondary.expiry == WeatherFixture.now.addingTimeInterval(30))
        #expect(secondary.fields["unit"] == .string("°C"))
        #expect(secondary.fields["temp"] == .number(0))
        #expect(secondary.fields["alerts"] == .array([]))
        #expect(secondary.fields["alertAvailability"] == .string("unsupported"))
    }

    @Test func unalteredWarningsAndAttribution() throws {
        let result = try WeatherFixture.report().value(cached: true)
        #expect(result["cacheState"] == .string("cached"))
        let alert = try #require(result["alerts"]?.arrayValue?.first)
        #expect(alert["summary"] == .string(WeatherFixture.alert.summary))
        #expect(alert["source"] == .string(WeatherFixture.alert.source))
        #expect(alert["detailsURL"] == .string(WeatherFixture.alert.details.absoluteString))
        #expect(result["attribution"]?["legalPageURL"] == .string(WeatherFixture.credit.legal.absoluteString))
        #expect(result["attribution"]?["combinedMarkLightURL"] == .string(WeatherFixture.credit.light.absoluteString))
        #expect(result["attribution"]?["combinedMarkDarkURL"] == .string(WeatherFixture.credit.dark.absoluteString))
    }

    @Test func refuseInvalidOrOversizeReports() throws {
        let invalid = ["https://evilapple.com/", "https://weather.apple.com.example.org/", "http://apple.com/",
                       "https://alice@apple.com/", "https://apple.com:8443/", "file:///tmp/test", "https://mzstatic.com/",
                       "https://%61pple.com/", "https://apple.com:/", "https://.apple.com/", "https://a..apple.com/",
                       "https://a-.apple.com/", "https://-a.apple.com/"]
        for link in invalid {
            let url = try #require(URL(string: link))
            let alert = AppleWeatherForecast.Alert(summary: "Warning", source: "Test", details: url, region: nil, severity: .minor)
            #expect(throws: AppleFailure.unavailable) { try WeatherFixture.report(alerts: [alert]) }
        }
        let bad = AppleWeatherForecast.Credit(name: "Test", legal: WeatherFixture.credit.legal,
                                               dark: URL(string: "https://invalid.test/")!, light: WeatherFixture.credit.light)
        #expect(throws: AppleFailure.unavailable) { try WeatherFixture.report(credit: bad) }
        #expect(throws: AppleFailure.unavailable) { try WeatherFixture.report(lifetime: 0) }
        #expect(throws: AppleFailure.unavailable) { try WeatherFixture.report(humidity: .nan) }
        #expect(throws: AppleFailure.tooLarge) { try WeatherFixture.report(alerts: Array(repeating: WeatherFixture.alert, count: 65)) }
        let huge = AppleWeatherForecast.Alert(summary: String(repeating: "!", count: 524_288), source: "Test",
                                              details: WeatherFixture.alert.details, region: nil, severity: .minor)
        #expect(throws: AppleFailure.tooLarge) { try WeatherFixture.report(alerts: [huge]) }
    }
}
