import AidesCore
import Foundation
import WeatherKit

struct AppleWeatherPlace: Codable, Sendable, Equatable {
    let latitude: Double
    let longitude: Double
    let zone: TimeZone
    let fahrenheit: Bool

    init?(latitude: Double, longitude: Double, zone: String, fahrenheit: Bool) {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude),
              TimeZone.knownTimeZoneIdentifiers.contains(zone), let timeZone = TimeZone(identifier: zone)
        else { return nil }
        self.latitude = latitude
        self.longitude = longitude
        self.zone = timeZone
        self.fahrenheit = fahrenheit
    }
}

/// The WeatherKit objects and their metadata (including coordinates) stay on
/// the executing Mac. Only this bounded display projection crosses the bridge.
struct AppleWeatherForecast: Sendable {
    typealias JSON = ComponentJSON
    let fields: [String: JSON]
    let expiry: Date

    struct Observation {
        let date: Date
        let temperature, feels: Measurement<UnitTemperature>
        let humidity: Double
        let uv: Int
        let speed: Measurement<UnitSpeed>
        let direction: Measurement<UnitAngle>
        let visibility: Measurement<UnitLength>
        let condition: WeatherCondition
    }

    struct Day {
        let date: Date
        let low, high: Measurement<UnitTemperature>
        let chance: Double
        let uv: Int
        let speed: Measurement<UnitSpeed>
        let direction: Measurement<UnitAngle>
        let condition: WeatherCondition
        let sunrise, sunset: Date?
    }

    struct Credit {
        let name: String
        let legal, dark, light: URL
    }

    struct Alert {
        let summary, source: String
        let details: URL
        let region: String?
        let severity: WeatherSeverity
    }

    init(place: AppleWeatherPlace, now: Date, weather: Weather, attribution: WeatherAttribution) throws {
        let current = weather.currentWeather
        let alerts = weather.weatherAlerts ?? []
        let metadata = [current.metadata, weather.hourlyForecast.metadata, weather.dailyForecast.metadata]
            + alerts.map(\.metadata)
        try self.init(
            place: place, now: now, updated: current.metadata.date,
            expires: metadata.map(\.expirationDate).min() ?? now,
            credit: Credit(name: attribution.serviceName, legal: attribution.legalPageURL,
                           dark: attribution.combinedMarkDarkURL, light: attribution.combinedMarkLightURL),
            current: Observation(date: current.date, temperature: current.temperature, feels: current.apparentTemperature,
                                 humidity: current.humidity, uv: current.uvIndex.value, speed: current.wind.speed,
                                 direction: current.wind.direction, visibility: current.visibility, condition: current.condition),
            rainRate: current.precipitationIntensity,
            hours: weather.hourlyForecast.lazy.filter { $0.date.addingTimeInterval(3600) > now }.prefix(24).map {
                (Observation(date: $0.date, temperature: $0.temperature, feels: $0.apparentTemperature,
                             humidity: $0.humidity, uv: $0.uvIndex.value, speed: $0.wind.speed,
                             direction: $0.wind.direction, visibility: $0.visibility, condition: $0.condition),
                 $0.precipitationChance)
            },
            days: weather.dailyForecast.prefix(10).map {
                Day(date: $0.date, low: $0.lowTemperature, high: $0.highTemperature, chance: $0.precipitationChance,
                    uv: $0.uvIndex.value, speed: $0.wind.speed, direction: $0.wind.direction, condition: $0.condition,
                    sunrise: $0.sun.sunrise, sunset: $0.sun.sunset)
            },
            availability: weather.availability.alertAvailability,
            alerts: alerts.map {
                Alert(summary: $0.summary, source: $0.source, details: $0.detailsURL, region: $0.region, severity: $0.severity)
            })
    }

    init(place: AppleWeatherPlace, now: Date, updated: Date, expires: Date, credit: Credit,
         current: Observation, rainRate: Measurement<UnitSpeed>, hours: [(Observation, Double)],
         days: [Day], availability: WeatherAvailability.AvailabilityKind, alerts: [Alert]) throws {
        let dateFormat = ISO8601DateFormatter()
        dateFormat.timeZone = place.zone
        func time(_ date: Date) -> JSON { .string(dateFormat.string(from: date)) }
        func number(_ value: Double) throws -> JSON {
            guard value.isFinite, abs(value) < 1e9 else { throw AppleFailure.unavailable }
            return .number((value * 100).rounded() / 100)
        }
        func percent(_ value: Double) throws -> JSON {
            guard (0...1).contains(value) else { throw AppleFailure.unavailable }
            return try number(value * 100)
        }
        func temperature(_ measurement: Measurement<UnitTemperature>) throws -> JSON {
            try number(measurement.converted(to: place.fahrenheit ? .fahrenheit : .celsius).value)
        }
        func reading(_ observation: Observation) throws -> [String: JSON] {
            try [
                "time": time(observation.date), "temp": temperature(observation.temperature),
                "feels": temperature(observation.feels), "humidity": percent(observation.humidity),
                "uv": number(Double(observation.uv)), "condition": .string(observation.condition.rawValue),
                "wind": number(observation.speed.converted(to: .kilometersPerHour).value),
                "direction": number(observation.direction.converted(to: .degrees).value),
                "visibility": number(observation.visibility.converted(to: .kilometers).value)
            ]
        }

        // Honor the shortest provider expiry, including every alert, and do
        // not retain even long-lived responses beyond the short display TTL.
        let deadline = min(expires, now.addingTimeInterval(300))
        guard deadline.timeIntervalSince(now) >= 1 else { throw AppleFailure.unavailable }
        var output = try reading(current)
        output["provider"] = .string("apple.weather")
        output["unit"] = .string(place.fahrenheit ? "°F" : "°C")
        output["timeZone"] = .string(place.zone.identifier)
        output["rainRate"] = try number(rainRate.converted(to: .kilometersPerHour).value * 1_000_000)
        output["fetchedAt"] = time(now)
        output["expiresAt"] = time(deadline)
        output["updatedAt"] = time(updated)
        output["cacheState"] = .string("fresh")
        output["hourly"] = .array(try hours.prefix(24).map { item, chance in
            var fields = try reading(item)
            fields["chance"] = try percent(chance)
            return .object(fields)
        })
        output["daily"] = .array(try days.prefix(10).map { day in
            var fields: [String: JSON] = try [
                "day": .string(String(dateFormat.string(from: day.date).prefix(10))),
                "low": temperature(day.low), "high": temperature(day.high), "chance": percent(day.chance),
                "uv": number(Double(day.uv)), "condition": .string(day.condition.rawValue),
                "wind": number(day.speed.converted(to: .kilometersPerHour).value),
                "direction": number(day.direction.converted(to: .degrees).value)
            ]
            fields["sunrise"] = day.sunrise.map(time)
            fields["sunset"] = day.sunset.map(time)
            return .object(fields)
        })
        output["attribution"] = try .object([
            "serviceName": Self.original(credit.name), "legalPageURL": Self.link(credit.legal),
            "combinedMarkDarkURL": Self.link(credit.dark, mark: true),
            "combinedMarkLightURL": Self.link(credit.light, mark: true)
        ])
        output["alertAvailability"] = .string(availability.rawValue)
        // Never truncate an alert, remove its agency, or silently skip bad links.
        guard alerts.count <= 64 else { throw AppleFailure.tooLarge }
        output["alerts"] = .array(try alerts.map { alert in
            var fields: [String: JSON] = try [
                "summary": Self.original(alert.summary), "source": Self.original(alert.source),
                "detailsURL": Self.link(alert.details), "severity": .string(alert.severity.rawValue)
            ]
            fields["region"] = alert.region.map(JSON.string)
            return .object(fields)
        })
        guard try JSONEncoder().encode(JSON.object(output)).count <= 512 * 1024 else { throw AppleFailure.tooLarge }
        self.fields = output
        self.expiry = deadline
    }

    private static func original(_ value: String) throws -> JSON {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AppleFailure.unavailable }
        return .string(value)
    }

    private static func link(_ url: URL, mark: Bool = false) throws -> JSON {
        guard validURL(url, mark: mark) else { throw AppleFailure.unavailable }
        return .string(url.absoluteString)
    }

    /// Apply the same allowlist when projecting SDK values and rendering a
    /// paired response. Only an unambiguous HTTPS authority can be followed.
    static func validURL(_ url: URL, mark: Bool = false) -> Bool {
        let text = url.absoluteString
        guard text.hasPrefix("https://"), text.utf8.count <= 8192, url.baseURL == nil,
              let raw = url.host(percentEncoded: true), raw.utf8.count <= 253,
              text.dropFirst(8).prefix(while: { !"/?#".contains($0) }) == raw,
              raw.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                  label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else { return false }
        let host = raw.lowercased()
        return host == "apple.com" || host.hasSuffix(".apple.com") ||
            (mark && (host == "mzstatic.com" || host.hasSuffix(".mzstatic.com")))
    }

    func value(cached: Bool) -> JSON {
        var value = fields
        if cached { value["cacheState"] = .string("cached") }
        return .object(value)
    }
}
