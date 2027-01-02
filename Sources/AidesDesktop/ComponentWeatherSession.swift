import AidesCore
import Foundation
import CoreGraphics

/// Created only after a foreground component view obtained a verified
/// report and its required attribution. A widget never requests either.
struct WeatherProjection {
    let view: ComponentJSON
    let report: WeatherDisplay
    let markURL: URL
    let mark: CGImage
}

/// A matching operation name or a provider string in a result is not authority.
/// Even a malformed weather binding must stay out of the general page renderer.
extension ComponentClient {
    func usesAppleWeather(_ page: ComponentJSON) -> Bool {
        guard let connector = bindings.first(where: { $0["id"] == page["connector"] }) else { return false }
        if connector["apple"]?.text("profile") == WeatherSession.profile { return true }
        let package = installations.first { $0["id"] == page["installation"] }
        return package?["connectors"]?[connector.text("entry")]?.items("operations").contains {
            $0["execution"]?["profile"]?.text("id") == WeatherSession.profile
        } == true
    }
}

struct WeatherSession: Equatable {
    static let profile = "apple.weather"
    let epoch: UUID
    let binding: ComponentJSON
    let connector: ComponentJSON
    let target: UUID
    let restart: UUID

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.epoch == rhs.epoch && lhs.target == rhs.target && lhs.restart == rhs.restart &&
        lhs.connector == rhs.connector &&
        lhs.binding.updating("widgetLayout", nil) == rhs.binding.updating("widgetLayout", nil)
    }

    @MainActor
    init?(client: ComponentClient, binding: ComponentJSON, restart: UUID) {
        let kind = binding.text("kind")
        guard ["view","widget"].contains(kind), client.areaEnabled, client.bindings.contains(binding),
              binding.flag("enabled"), binding.items("projects").isEmpty,
              binding["widgetLayout"]?.flag("hidden") != true, !client.pagePresentation(binding).needsReview,
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let source = connector["apple"], source.text("profile") == Self.profile,
              source["revision"] == connector["version"], !source.text("label").trimmed.isEmpty,
              source.strings("actions").contains("forecast"), connector.strings("operations").contains("forecast"),
              connector.strings("resources").contains("apple"), let target = UUID(uuidString: source.text("device")),
              let package = client.installations.first(where: { $0["id"] == binding["installation"] }),
              package.canJoinArea, package.isOfficial, client.isMember(package),
              let operations = package["connectors"]?[connector.text("entry")]?.items("operations"),
              operations.count == 1, let operation = operations.first,
              AppleRoute.resolve(operation, caller: kind)?.profile == Self.profile,
              Set(operation.strings("availability")).isSubset(of: ["view","widget"])
        else { return nil }
        self.epoch = client.displayEpoch(binding)
        self.binding = binding
        self.connector = connector
        self.target = target
        self.restart = restart
    }

    @MainActor
    func loadPage(client: ComponentClient, current: () -> Bool) async throws -> ComponentPage {
        try Task.checkCancellation()
        guard current(), client.displayEpoch(binding) == epoch else { throw CancellationError() }
        let response = try await client.pageRequest("page", binding: binding)
        try Task.checkCancellation()
        guard current(), client.displayEpoch(binding) == epoch else { throw CancellationError() }
        let item = client.installations.first { $0["id"] == binding["installation"] }
        let page = try ComponentPage(response["page"] ?? .null, tables: item?["locales"]?.objectValue ?? [:],
                                     preferences: client.componentPreferences)
        guard AppleRoute.acceptsWeatherPage(page.content), page.sources.count == 1
        else { throw ComponentPage.Invalid.unsupported }
        return page
    }

    @MainActor
    func read(client: ComponentClient, current: () -> Bool, now: () -> Date = { .now }) async throws
        -> (ComponentPage, WeatherDisplay) {
        let page = try await loadPage(client: client, current: current)
        guard binding.text("kind") == "view", let source = page.sources.first else {
            throw ComponentPage.Invalid.unsupported
        }
        let result = try await client.pageRequest("invoke", binding: binding, fields: [
            "operation": .string("forecast"), "source": .string(source.fieldID), "input": .object([:]),
            "readOnly": .bool(true), "requestID": .string(UUID().uuidString)
        ])
        try Task.checkCancellation()
        guard current(), client.displayEpoch(binding) == epoch else { throw CancellationError() }
        if let issue = AppleFailure(rawValue: result.text("appleFailure")), let message = WeatherSetup.message(issue) {
            throw ServerError.response(status: 400, message: message)
        }
        if let message = result.appleGatewayNotice {
            throw ServerError.response(status: 400, message: message)
        }
        guard result.text("status") == "ok", let data = result["data"] else {
            throw ServerError.response(status: 403, message: L10n.text("Check access on the selected Mac and select the source again."))
        }
        return (page, try WeatherDisplay(data, now: now()))
    }
}

/// Validate the projection again on the *displaying* Mac. Its clock may differ
/// from that of the executing Mac. No partial, expired or uncredited rendering.
struct WeatherDisplay {
    struct Alert {
        let summary, source, severity: String
        let region: String?
        let details: URL
    }

    enum Failure: LocalizedError {
        case invalid, expired, attribution
        var errorDescription: String? {
            switch self {
            case .invalid: L10n.text("The forecast is incomplete. Reload to try again.")
            case .expired: L10n.text("The forecast has expired. Reload for current conditions.")
            case .attribution: L10n.text("Could not load Apple Weather attribution. Check the connection and reload.")
            }
        }
    }

    let values: ComponentJSON
    let name: String
    let legal, dark, light: URL
    let alerts: [Alert]
    let fetched, expiry: Date
    let zone: TimeZone

    func timestamp(_ raw: String, dayOnly: Bool, locale: Locale = L10n.locale) -> String {
        if dayOnly {
            // A forecast day is a civil date at the location, not a UTC instant.
            guard let day = try? Date(raw, strategy: .iso8601.year().month().day()) else { return "—" }
            return day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, timeZone: .gmt))
        }
        guard let date = try? Date(raw, strategy: .iso8601) else { return "—" }
        // Keep the place's offset visible during the repeated hour at the end of DST.
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale, timeZone: zone)
            .timeZone(.iso8601(.long)))
    }

    func current(at date: Date) -> Bool {
        date >= fetched && date < expiry
    }

    init(_ data: ComponentJSON, now: Date) throws {
        let format = ISO8601DateFormatter()
        guard data.text("provider") == WeatherSession.profile,
              ["°C","°F"].contains(data.text("unit")), ["fresh","cached"].contains(data.text("cacheState")),
              let zone = TimeZone(identifier: data.text("timeZone")),
              let fetched = format.date(from: data.text("fetchedAt")),
              let expiry = format.date(from: data.text("expiresAt")),
              (0...300).contains(expiry.timeIntervalSince(fetched)),
              let hourly = data["hourly"]?.arrayValue, hourly.count <= 24,
              let daily = data["daily"]?.arrayValue, daily.count <= 10,
              let rows = data["alerts"]?.arrayValue, rows.count <= 64,
              ["available","unsupported","temporarilyUnavailable","unknown"].contains(data.text("alertAvailability")),
              let credit = data["attribution"] else { throw Failure.invalid }
        self.zone = zone
        self.fetched = fetched
        self.expiry = expiry
        guard fetched <= now, now < expiry else { throw Failure.expired }
        format.timeZone = zone
        func timestamp(_ value: String) -> Bool {
            guard let date = format.date(from: value) else { return false }
            return format.string(from: date) == value
        }
        let dayFormat = ISO8601DateFormatter()
        dayFormat.formatOptions = [.withFullDate]
        func calendarDay(_ value: String) -> Bool {
            guard let day = dayFormat.date(from: value) else { return false }
            return dayFormat.string(from: day) == value
        }
        func measures(_ row: ComponentJSON, _ keys: [String]) -> Bool {
            guard !row.text("condition").trimmed.isEmpty else { return false }
            for key in keys + ["uv","wind","direction"] {
                guard case let .number(number) = row[key], number.isFinite, abs(number) < 1e9 else { return false }
                if ["chance","humidity"].contains(key), !(0...100).contains(number) { return false }
                if ["uv","wind","visibility","rainRate"].contains(key), number < 0 { return false }
                if key == "direction", !(0...360).contains(number) { return false }
            }
            return true
        }
        let observation = ["temp","feels","humidity","visibility"]
        guard timestamp(data.text("fetchedAt")), timestamp(data.text("expiresAt")),
              timestamp(data.text("time")), timestamp(data.text("updatedAt")),
              measures(data, observation + ["rainRate"]),
              hourly.allSatisfy({ timestamp($0.text("time")) && measures($0, observation + ["chance"]) }),
              daily.allSatisfy({ day in
                  calendarDay(day.text("day")) &&
                  measures(day, ["low","high","chance"]) &&
                  ["sunrise","sunset"].allSatisfy { day[$0] == nil || timestamp(day.text($0)) }
              }) else { throw Failure.invalid }
        func original(_ row: ComponentJSON, _ key: String) throws -> String {
            guard let value = row[key]?.stringValue, !value.trimmed.isEmpty else { throw Failure.invalid }
            return value
        }
        func link(_ row: ComponentJSON, _ key: String, mark: Bool = false) throws -> URL {
            guard let url = URL(string: row.text(key), encodingInvalidCharacters: false),
                  AppleWeatherForecast.validURL(url, mark: mark) else { throw Failure.attribution }
            return url
        }
        name = try original(credit, "serviceName")
        legal = try link(credit, "legalPageURL")
        dark = try link(credit, "combinedMarkDarkURL", mark: true)
        light = try link(credit, "combinedMarkLightURL", mark: true)
        alerts = try rows.map {
            try Alert(summary: original($0, "summary"), source: original($0, "source"),
                      severity: original($0, "severity"), region: $0["region"]?.stringValue,
                      details: link($0, "detailsURL"))
        }
        values = data
    }
}
