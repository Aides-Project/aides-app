import AidesCore
import CoreLocation
import CryptoKit
import Foundation
import WeatherKit

@MainActor
protocol AppleWeatherSource {
    var eligible: Bool { get }
    func choose() async throws -> AppleWeatherPlace
    func cancel()
    func key(create: Bool) async throws -> SymmetricKey
    func fetch(_ place: AppleWeatherPlace,
               check: @MainActor () async throws -> Void) async throws -> AppleWeatherForecast
}

@MainActor
private final class SystemWeatherSource: AppleWeatherSource {
    private let picker = AppleWeatherPicker()

    var eligible: Bool { ApplePrivacy.permits(profile: "apple.weather", operation: "forecast") }
    func choose() async throws -> AppleWeatherPlace { try await picker.select() }
    func cancel() { picker.cancel() }

    func key(create: Bool) async throws -> SymmetricKey {
        try await AppleWeatherKey.shared.load(create: create)
    }

    func fetch(_ place: AppleWeatherPlace,
               check: @MainActor () async throws -> Void) async throws -> AppleWeatherForecast {
        try await check()
        let service = WeatherService.shared
        let credit = try await service.attribution
        try await check()
        let location = CLLocation(latitude: place.latitude, longitude: place.longitude)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = place.zone
        let start = calendar.dateInterval(of: .hour, for: .now)?.start ?? .now
        let (current, hourly, daily, alerts, availability) = try await service.weather(
            for: location, including: .current, .hourly(startDate: start, endDate: start.addingTimeInterval(86_400)),
            .daily, .alerts, .availability)
        try await check()
        return try AppleWeatherForecast(place: place, now: .now, current: current, hourly: hourly, daily: daily,
                                        alerts: alerts ?? [], availability: availability, attribution: credit)
    }
}

@MainActor
final class AppleWeatherAdapter: AppleServiceAdapter {
    let profile = "apple.weather"
    private static let processQuota = WeatherQuota(.apple)
    private let quota: WeatherQuota
    private let source: any AppleWeatherSource
    private let now: () -> Date
    private let clock: () -> ContinuousClock.Instant
    private var session = UUID()
    private var active: Task<AppleWeatherForecast, Error>?
    private var blockedUntil = Date.distantPast
    private var attempts: [SHA256.Digest: Date] = [:]
    private var reports: [String: AppleWeatherForecast] = [:]
    private var eviction: Task<Void, Never>?

    convenience init() { self.init(source: SystemWeatherSource(), quota: Self.processQuota) }

    init(source: any AppleWeatherSource, quota: WeatherQuota = WeatherQuota(.apple),
         clock: @escaping () -> ContinuousClock.Instant = { .now }, now: @escaping () -> Date = { .now }) {
        self.clock = clock
        self.quota = quota
        self.source = source
        self.now = now
    }

    private var available: Bool { source.eligible && blockedUntil <= now() }

    func status() async -> AppleServiceStatus {
        guard source.eligible else {
            clearReports()
            return AppleServiceStatus(profile: profile, access: .unavailable)
        }
        guard blockedUntil <= now() else {
            return AppleServiceStatus(profile: profile, access: .denied, operations: ["forecast"])
        }
        // A signed candidate can choose a point. WeatherKit has no permission
        // probe independent of a request. Never send a point during discovery.
        return AppleServiceStatus(profile: profile, access: .unknown, operations: ["forecast"])
    }

    func disconnect() {
        session = UUID()
        source.cancel()
        active?.cancel()
        clearReports()
    }

    private func clearReports() {
        eviction?.cancel()
        eviction = nil
        reports.removeAll()
    }

    private func expireReports() {
        eviction?.cancel()
        let time = now()
        reports = reports.filter { $0.value.expiry > time }
        guard let expiry = reports.values.map(\.expiry).min() else { return }
        eviction = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(expiry.timeIntervalSince(time))) }
            catch { return }
            self?.expireReports()
        }
    }

    private func verify(_ current: UUID) throws {
        try Task.checkCancellation()
        guard session == current else { throw AppleFailure.revoked }
        guard available else {
            clearReports()
            throw AppleFailure.unavailable
        }
    }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let current = session
        let call = request.invocation
        guard call.profile == profile, call.operation == "selectSource", call.authorization, !call.mutation,
              call.caller == "view", call.resource.isEmpty, request.actions == ["forecast"],
              call.input == .object(["actions": .array([.string("forecast")])]) else { throw AppleFailure.invalid }
        try await request.check()
        try verify(current)
        let place = try await source.choose()
        try await request.check()
        try verify(current)
        let key = try await source.key(create: true)
        try await request.check()
        try verify(current)
        let handle = try AppleWeatherLocation.seal(place, for: call, key: key)
        let unit = place.fahrenheit ? "°F" : "°C"
        return AppleSourceSelection(resourceID: handle, label: "Apple Weather · \(place.zone.identifier) · \(unit)")
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        let current = session
        let call = request.invocation
        // A model cannot guarantee unmodified warning text, embedded detail
        // links and the required trademark. Only native display is permitted.
        guard call.profile == profile, call.operation == "forecast", !call.authorization, !call.mutation,
              call.input == .object([:]), !call.resource.isEmpty else { throw AppleFailure.invalid }
        guard ["view", "widget"].contains(call.caller) else { throw AppleFailure.unauthorized }
        func check() async throws {
            try await request.check()
            try verify(current)
        }
        do {
            try await check()
            let key = try await source.key(create: false)
            let place = try AppleWeatherLocation.open(call, key: key)
            try await check()
            let time = now()
            if let report = reports[call.resource], report.expiry > time {
                return report.value(cached: true)
            }
            // One on-demand request per grant per minute, including failures.
            // No timer-based refresh, retry, service fallback or paid upgrade.
            attempts = attempts.filter { time.timeIntervalSince($0.value) < 60 }
            let grant = SHA256.hash(data: Data(call.resource.utf8))
            guard active == nil, attempts[grant] == nil, quota.reserve(at: clock()) else { throw AppleFailure.busy }
            attempts[grant] = time
            let task = Task { try await source.fetch(place, check: check) }
            active = task
            defer { active = nil }
            let report = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try await check()
            guard report.expiry > now() else { throw AppleFailure.unavailable }
            if reports.count >= 16, let oldest = reports.min(by: { $0.value.expiry < $1.value.expiry }) {
                reports[oldest.key] = nil
            }
            reports[call.resource] = report
            expireReports()
            return report.value(cached: false)
        } catch {
            reports[call.resource] = nil
            if let failure = error as? AppleFailure { throw failure }
            if error is CancellationError || Task.isCancelled { throw AppleFailure.cancelled }
            if error as? WeatherError == .permissionDenied {
                // Service refusal supersedes a qualifying local signature.
                blockedUntil = now().addingTimeInterval(300)
                clearReports()
                throw AppleFailure.unauthorized
            }
            if let url = error as? URLError {
                switch url.code {
                case .timedOut: throw AppleFailure.timeout
                case .cancelled: throw AppleFailure.cancelled
                case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost:
                    throw AppleFailure.offline
                default: break
                }
            }
            throw AppleFailure.unavailable
        }
    }
}
