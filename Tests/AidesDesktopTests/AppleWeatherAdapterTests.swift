import AidesCore
import CryptoKit
import Foundation
import Testing
import WeatherKit
@testable import AidesDesktop

@MainActor
private final class SyntheticWeatherSource: AppleWeatherSource {
    var eligible = true
    var interaction = AppleSession.headless
    var place = WeatherFixture.place
    var key = SymmetricKey(size: .bits256)
    var now = WeatherFixture.now
    var elapsed: Double?
    var lifetime: Double = 300
    var error: Error?
    var duringSelection: (() -> Void)?
    var duringFetch: (() -> Void)?
    var hold = false
    var selections = 0, creations = 0, reads = 0, fetches = 0, cancels = 0

    func choose() async throws -> AppleWeatherPlace {
        selections += 1
        duringSelection?()
        return place
    }

    func cancel() { cancels += 1 }

    func key(create: Bool) async throws -> SymmetricKey {
        if create { creations += 1 }
        else { reads += 1 }
        return key
    }

    func fetch(_ point: AppleWeatherPlace,
               check: @MainActor () async throws -> Void) async throws -> AppleWeatherForecast {
        try await check()
        fetches += 1
        duringFetch?()
        if hold { try await Task.sleep(for: .seconds(10)) }
        if let error { throw error }
        try await check()
        return try WeatherFixture.report(place: point, now: now, lifetime: lifetime)
    }

    func adapter(quota: WeatherQuota = WeatherQuota(.apple)) -> AppleWeatherAdapter {
        let start = ContinuousClock.now
        return AppleWeatherAdapter(source: self, quota: quota, clock: {
            start + .seconds(self.elapsed ?? self.now.timeIntervalSince(WeatherFixture.now))
        }) { self.now }
    }
}

@MainActor
struct AppleWeatherAdapterTests {
    private func choice(_ binding: WeatherBinding = .init(), actions: [String] = ["forecast"]) -> AppleSourceRequest {
        AppleSourceRequest(invocation: binding.invocation(select: true), actions: actions, expires: .distantFuture) {}
    }

    private func selected(_ adapter: AppleWeatherAdapter) async throws -> WeatherBinding {
        var binding = WeatherBinding()
        let selection = try await adapter.selectSource(choice(binding))
        #expect(selection.label.contains("Apple Weather"))
        #expect(!selection.label.contains("40.7"))
        binding.resource = selection.resourceID
        return binding
    }

    private func request(_ binding: WeatherBinding, caller: String = "view", expires: Date = .distantFuture,
                         check: @escaping @Sendable () async throws -> Void = {}) -> AppleServiceRequest {
        AppleServiceRequest(invocation: binding.invocation(caller: caller), expires: expires, validate: check)
    }

    @Test func unsignedTestRunnerCannotRequestWeather() async throws {
        let adapter = AppleWeatherAdapter()
        let status = await adapter.status()
        #expect(status.access == .unavailable && status.operations.isEmpty)
        await #expect(throws: AppleFailure.unavailable) { try await adapter.selectSource(choice()) }
        var fake = WeatherBinding()
        fake.resource = "wk1.test"
        await #expect(throws: AppleFailure.unavailable) { try await adapter.execute(request(fake)) }
    }

    @Test func selectionIsExplicitAndRevalidated() async throws {
        let source = SyntheticWeatherSource()
        let adapter = source.adapter()
        #expect(await adapter.status().access == .unknown)
        #expect(await adapter.status().operations == ["forecast"])
        #expect(source.selections + source.creations + source.reads + source.fetches == 0)
        await #expect(throws: AppleFailure.invalid) { try await adapter.selectSource(choice(actions: ["forecast", "locate"])) }
        #expect(source.selections == 0)
        source.duringSelection = { [weak source] in source?.eligible = false }
        await #expect(throws: AppleFailure.unavailable) { try await adapter.selectSource(choice()) }
        #expect(source.creations == 0)
        source.eligible = true
        source.duringSelection = { [weak adapter] in adapter?.disconnect() }
        await #expect(throws: AppleFailure.revoked) { try await adapter.selectSource(choice()) }
        #expect(source.creations == 0)
        source.duringSelection = nil
        _ = try await selected(adapter)
        #expect(source.creations == 1 && source.fetches == 0)
    }

    @Test func rejectsNonDisplayAndUntrustedInputs() async throws {
        let source = SyntheticWeatherSource()
        let adapter = source.adapter()
        let binding = try await selected(adapter)
        for caller in ["agent", "automation", "unsupported"] {
            await #expect(throws: AppleFailure.unauthorized) { try await adapter.execute(request(binding, caller: caller)) }
        }
        for invocation in [binding.invocation(operation: "locate"), binding.invocation(mutation: true),
                           binding.invocation(select: true), binding.invocation(input: .object(["latitude": .number(0)]))] {
            let invalid = AppleServiceRequest(invocation: invocation, expires: .distantFuture) {}
            await #expect(throws: AppleFailure.invalid) { try await adapter.execute(invalid) }
        }
        await #expect(throws: AppleFailure.timeout) { try await adapter.execute(request(binding, expires: .distantPast)) }
        #expect(source.reads == 0 && source.fetches == 0)
        var changed = binding
        changed.generation = UUID()
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(request(changed)) }
        #expect(source.fetches == 0)
    }

    @Test func boundedCacheIsScopedAndCannotBypassLeaseOrKey() async throws {
        let source = SyntheticWeatherSource()
        let adapter = source.adapter()
        let first = try await selected(adapter)
        let fresh = try await adapter.execute(request(first))
        #expect(fresh["cacheState"] == .string("fresh"))
        #expect(fresh["unit"] == .string("°F"))
        let cached = try await adapter.execute(request(first, caller: "widget"))
        #expect(cached["cacheState"] == .string("cached"))
        #expect(source.fetches == 1 && source.reads == 2)
        source.place = try #require(AppleWeatherPlace(latitude: 30, longitude: 120, zone: "Asia/Shanghai", fahrenheit: false))
        let second = try await selected(adapter)
        let other = try await adapter.execute(request(second))
        #expect(other["unit"] == .string("°C") && other["timeZone"] == .string("Asia/Shanghai"))
        #expect(source.fetches == 2)
        await #expect(throws: AppleFailure.revoked) {
            try await adapter.execute(request(first) { throw AppleFailure.revoked })
        }
        source.key = SymmetricKey(size: .bits256)
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(request(second)) }
        #expect(source.fetches == 2)
    }

    @Test func expiryThrottlingDisconnectAndRecovery() async throws {
        let source = SyntheticWeatherSource()
        source.lifetime = 20
        let adapter = source.adapter()
        let binding = try await selected(adapter)
        _ = try await adapter.execute(request(binding))
        source.now.addTimeInterval(20)
        await #expect(throws: AppleFailure.busy) { try await adapter.execute(request(binding)) }
        source.now.addTimeInterval(41)
        source.lifetime = 300
        _ = try await adapter.execute(request(binding))
        adapter.disconnect()
        source.now.addTimeInterval(61)
        let result = try await adapter.execute(request(binding))
        #expect(result["cacheState"] == .string("fresh"))
        #expect(source.fetches == 3 && source.cancels == 1)
        source.eligible = false
        await #expect(throws: AppleFailure.unavailable) { try await adapter.execute(request(binding)) }
        source.eligible = true
        source.now.addTimeInterval(61)
        _ = try await adapter.execute(request(binding))
        #expect(source.fetches == 4)
    }

    @Test func clockChangesCannotExtendCacheOrShortenRefusalAndRetryLimits() async throws {
        let source = SyntheticWeatherSource()
        source.elapsed = 0
        source.lifetime = 90
        let adapter = source.adapter()
        let binding = try await selected(adapter)
        _ = try await adapter.execute(request(binding))
        source.elapsed = 91
        source.now.addTimeInterval(10)
        let replacement = try await adapter.execute(request(binding))
        #expect(replacement["cacheState"] == .string("fresh"))
        #expect(source.fetches == 2)
        source.now.addTimeInterval(-1)
        await #expect(throws: AppleFailure.busy) { try await adapter.execute(request(binding)) }
        source.now.addTimeInterval(3600)
        await #expect(throws: AppleFailure.busy) { try await adapter.execute(request(binding)) }
        source.elapsed = 151
        source.error = WeatherError.permissionDenied
        await #expect(throws: AppleFailure.unauthorized) { try await adapter.execute(request(binding)) }
        source.now.addTimeInterval(3600)
        #expect(await adapter.status().access == .denied)
        source.elapsed = 451
        #expect(await adapter.status().access == .unknown)
        #expect(source.fetches == 3)
    }

    @Test func serviceDenialInvalidatesOtherCachedForecasts() async throws {
        let source = SyntheticWeatherSource()
        let adapter = source.adapter()
        let first = try await selected(adapter)
        _ = try await adapter.execute(request(first))
        source.error = WeatherError.permissionDenied
        let second = try await selected(adapter)
        await #expect(throws: AppleFailure.unauthorized) { try await adapter.execute(request(second)) }
        #expect(await adapter.status().access == .denied)
        await #expect(throws: AppleFailure.unavailable) { try await adapter.execute(request(first)) }
        #expect(source.fetches == 2)
        source.now.addTimeInterval(301)
        source.error = nil
        #expect(await adapter.status().access == .unknown)
        _ = try await adapter.execute(request(first))
        #expect(source.fetches == 3)
    }

    @Test func noRetryOnOfflineTimeoutOrInvalidData() async throws {
        let source = SyntheticWeatherSource()
        let adapter = source.adapter()
        let binding = try await selected(adapter)
        let failures: [(Error, AppleFailure)] = [
            (URLError(.notConnectedToInternet), .offline), (URLError(.timedOut), .timeout),
            (URLError(.cancelled), .cancelled), (WeatherError.unknown, .unavailable),
            (AppleFailure.tooLarge, .tooLarge)
        ]
        for (error, expected) in failures {
            source.error = error
            await #expect(throws: expected) { try await adapter.execute(request(binding)) }
            await #expect(throws: AppleFailure.busy) { try await adapter.execute(request(binding)) }
            source.now.addTimeInterval(61)
        }
        #expect(source.fetches == failures.count)
    }

    @Test func perDesktopLimitAlsoBoundsDistinctGrants() async throws {
        let source = SyntheticWeatherSource()
        let adapter = source.adapter()
        for _ in 0..<8 { _ = try await adapter.execute(request(try await selected(adapter))) }
        let ninth = try await selected(adapter)
        await #expect(throws: AppleFailure.busy) { try await adapter.execute(request(ninth)) }
        #expect(source.fetches == 8)
        source.now.addTimeInterval(61)
        _ = try await adapter.execute(request(ninth))
        #expect(source.fetches == 9)
    }

    @Test func reconnectCannotResetTheForecastBudget() async throws {
        let quota = WeatherQuota(.apple)
        let source = SyntheticWeatherSource()
        for _ in 0..<8 {
            let adapter = source.adapter(quota: quota)
            _ = try await adapter.execute(request(try await selected(adapter)))
            adapter.disconnect()
        }
        let next = source.adapter(quota: quota)
        let binding = try await selected(next)
        await #expect(throws: AppleFailure.busy) { try await next.execute(request(binding)) }
        #expect(source.fetches == 8)
    }

    @Test func inFlightRevocationAndDisconnectCannotDeliver() async throws {
        let source = SyntheticWeatherSource()
        let adapter = source.adapter()
        let binding = try await selected(adapter)
        source.duringFetch = { [weak source] in source?.eligible = false }
        await #expect(throws: AppleFailure.unavailable) { try await adapter.execute(request(binding)) }
        source.eligible = true
        source.duringFetch = nil
        source.hold = true
        source.now.addTimeInterval(61)
        let pending = Task { try await adapter.execute(request(binding)) }
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while source.fetches < 2 && ContinuousClock.now < limit { await Task.yield() }
        try #require(source.fetches == 2)
        await #expect(throws: AppleFailure.busy) { try await adapter.execute(request(binding)) }
        adapter.disconnect()
        await #expect(throws: AppleFailure.cancelled) { try await pending.value }
        source.hold = false
        source.now.addTimeInterval(61)
        let result = try await adapter.execute(request(binding))
        #expect(result["cacheState"] == .string("fresh"))
        #expect(source.fetches == 3)
    }

    @Test func registrationRequiresInteractiveSessionAndEachLiveGrant() async throws {
        let source = SyntheticWeatherSource()
        let registry = AppleServiceRegistry([source.adapter()], session: { source.interaction },
            permits: { $0 == "apple.weather" && $1 == "forecast" })
        var binding = WeatherBinding()
        func deliver(_ call: AppleInvocation) async -> AppleResult {
            await registry.invoke(call, workspace: binding.workspace, device: binding.target,
                                  expires: .now.addingTimeInterval(30), lease: {})
        }
        #expect(await deliver(binding.invocation(select: true)).failure == .headless)
        source.interaction = .locked
        #expect(await deliver(binding.invocation(select: true)).failure == .locked)
        #expect(source.selections == 0)
        source.interaction = .interactive
        let selection = await deliver(binding.invocation(select: true))
        binding.resource = try #require(selection.value?["resourceID"]?.stringValue)
        let request = binding.invocation()
        let first = await deliver(request)
        #expect(first.value?["cacheState"] == .string("fresh"))
        #expect(await deliver(request).failure == .conflict)
        #expect(await deliver(binding.invocation(caller: "agent")).failure == .invalid)
        #expect(await deliver(binding.invocation(caller: "widget")).value?["cacheState"] == .string("cached"))
        let revoked = await registry.invoke(binding.invocation(), workspace: binding.workspace, device: binding.target,
                                            expires: .now.addingTimeInterval(30), lease: { throw AppleFailure.revoked })
        #expect(revoked.failure == .revoked)
        source.interaction = .locked
        #expect(await deliver(binding.invocation()).failure == .locked)
        registry.suspend()
        source.interaction = .interactive
        #expect(await deliver(binding.invocation()).failure == .busy)
        source.now.addTimeInterval(60)
        #expect(await deliver(binding.invocation()).value?["cacheState"] == .string("fresh"))
        registry.disconnect()
        #expect(await deliver(binding.invocation()).failure == .revoked)
        #expect(source.fetches == 2)
    }
}
