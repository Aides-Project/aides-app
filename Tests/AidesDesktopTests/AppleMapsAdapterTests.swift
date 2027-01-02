import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
private final class MapServiceSpy: AppleMapProvider {
    var locationAccess = AppleAccess.notDetermined
    var locationEligible = true
    var canOpen = true
    var prompted = 0
    var cancelled = 0
    var calls = [AppleMapAction]()
    var started: (() -> Void)?
    var callback: AppleMapCompletion?
    var reply: Result<AppleMapReply, AppleFailure>? = .success(.places([]))

    func preparePrompt() async throws { prompted += 1 }
    func start(_ action: AppleMapAction, finish: @escaping AppleMapCompletion) -> AppleMapCancellation {
        calls.append(action)
        callback = finish
        started?()
        if let reply { finish(reply) }
        return { self.cancelled += 1 }
    }
}

@MainActor
struct AppleMapsAdapterTests {
    private let f = AppleMapFixture()
    private let provider = MapServiceSpy()
    private let adapter: AppleMapsAdapter

    init() { adapter = AppleMapsAdapter(provider: provider) }

    private func execute(_ op: String, _ input: ComponentJSON, _ id: String, caller: String = "view",
                         expires: Date = .distantFuture,
                         check: @escaping @Sendable () async throws -> Void = {}) async throws -> ComponentJSON {
        try await adapter.execute(.init(invocation: f.call(op, input, id, caller: caller),
                                        expires: expires, validate: check))
    }

    @Test func permissionFailureLeavesManualActionsIndependent() async throws {
        let status = await adapter.status()
        #expect(status.access == .limited && status.operations.contains("locate"))
        #expect(provider.prompted == 0 && provider.calls.isEmpty)
        provider.started = { provider.locationAccess = .denied }
        provider.reply = .failure(.unauthorized)
        await #expect(throws: AppleFailure.unauthorized) { try await adapter.selectSource(f.selection()) }
        #expect(provider.prompted == 1 && provider.calls == [.authorizeLocation])
        provider.started = nil
        for denied in [AppleAccess.denied, .restricted, .unavailable] {
            provider.locationAccess = denied
            #expect(await adapter.status().operations == ["search", "geocode", "route", "open"])
            await #expect(throws: AppleFailure.unauthorized) { try await adapter.selectSource(f.selection()) }
        }
        let id = try await adapter.selectSource(f.selection(["route", "geocode", "search", "open"])).resourceID
        provider.reply = .success(.places([]))
        let rows = try await execute("geocode", f.query, id)
        #expect(rows == .object(["items": .array([])]))
        provider.reply = .success(.route([f.start, f.end], meters: 100, seconds: 12))
        let route = try await execute("route", f.trip, id)
        #expect(route["seconds"] == .number(12))
        #expect(provider.prompted == 1)
    }

    @Test func noSilentLocationEscalationOrPostRevocationRead() async throws {
        provider.locationEligible = false
        await #expect(throws: AppleFailure.unavailable) { try await adapter.selectSource(f.selection()) }
        #expect(!((await adapter.status()).operations.contains("locate")))
        #expect(provider.calls.isEmpty)
        provider.locationEligible = true
        provider.started = { provider.locationAccess = .authorized }
        provider.reply = .success(.authorized)
        let id = try await adapter.selectSource(f.selection(["locate"])).resourceID
        #expect(provider.calls == [.authorizeLocation])
        provider.started = nil
        provider.locationEligible = false
        await #expect(throws: AppleFailure.unavailable) { try await execute("locate", .object([:]), id) }
        provider.locationEligible = true
        provider.locationAccess = .notDetermined
        await #expect(throws: AppleFailure.unauthorized) { try await execute("locate", .object([:]), id) }
        #expect(provider.prompted == 1 && provider.calls.count == 1)
        provider.locationAccess = .authorized
        provider.started = { provider.locationAccess = .denied }
        provider.reply = .success(.location(f.start))
        await #expect(throws: AppleFailure.unauthorized) { try await execute("locate", .object([:]), id) }
        provider.started = nil
        provider.locationAccess = .authorized
        let fix = try await execute("locate", .object([:]), id)
        #expect(fix == .object(["point": f.start.json]))
        #expect(provider.calls == [.authorizeLocation, .locate, .locate])
    }

    @Test func receiptMustStillBeDeliverableAfterHandoff() async throws {
        actor Lease {
            var checked = false
            func validate() throws {
                if checked { throw AppleFailure.revoked }
                checked = true
            }
        }
        let id = try await adapter.selectSource(f.selection(["open"])).resourceID
        let point = ComponentJSON.object(["to": f.end.json])
        provider.canOpen = false
        await #expect(throws: AppleFailure.unavailable) { try await execute("open", point, id) }
        provider.canOpen = true
        await #expect(throws: AppleFailure.locked) { try await execute("open", point, id) { throw AppleFailure.locked } }
        #expect(provider.calls.isEmpty)
        provider.reply = .success(.opened)
        let lease = Lease()
        await #expect(throws: AppleFailure.unknown) {
            try await execute("open", point, id) { try await lease.validate() }
        }
        #expect(provider.calls == [.open(f.end)])
        let result = try await execute("open", point, id)
        #expect(result == .object(["opened": .bool(true)]))
    }

    @Test func timeoutCancelsReadsButNeverClaimsHandoffWasCancelled() async throws {
        let id = try await adapter.selectSource(f.selection(["search", "open"])).resourceID
        provider.reply = nil
        await #expect(throws: AppleFailure.timeout) {
            try await execute("search", f.query, id, expires: .now.addingTimeInterval(0.1))
        }
        await #expect(throws: AppleFailure.unknown) {
            try await execute("open", .object(["to": f.start.json]), id, expires: .now.addingTimeInterval(0.1))
        }
        #expect(provider.cancelled == 2 && provider.calls.count == 2)
    }

    @Test func disconnectedOrCancelledCallsCannotResumeNewRequests() async throws {
        let id = try await adapter.selectSource(f.selection(["search"])).resourceID
        provider.reply = nil
        let (events, sink) = AsyncStream.makeStream(of: Int.self)
        provider.started = { sink.yield(provider.calls.count) }
        var next = events.makeAsyncIterator()
        let old = Task { try await execute("search", f.query, id) }
        #expect(await next.next() == 1)
        let stale = try #require(provider.callback)
        await #expect(throws: AppleFailure.busy) { try await execute("search", f.query, id, caller: "agent") }
        #expect(provider.calls.count == 1)
        adapter.disconnect()
        await #expect(throws: AppleFailure.revoked) { try await old.value }
        let fresh = Task { try await execute("search", f.query, id) }
        #expect(await next.next() == 2)
        stale(.success(.places([])))
        fresh.cancel()
        await #expect(throws: AppleFailure.cancelled) { try await fresh.value }
        #expect(provider.cancelled == 2)
        provider.reply = .success(.places([]))
        #expect(try await execute("search", f.query, id) == .object(["items": .array([])]))
        sink.finish()
    }

    @Test func mapFailuresAreReportedOnceAndDoNotBlockANewApprovedRead() async throws {
        let id = try await adapter.selectSource(f.selection(["route", "search"])).resourceID
        for error in [AppleFailure.offline, .unavailable, .busy] {
            provider.reply = .failure(error)
            await #expect(throws: error) { try await execute("route", f.trip, id, caller: "agent") }
        }
        #expect(provider.calls == Array(repeating: .route(f.start, f.end, walking: true), count: 3))
        provider.reply = .success(.places([]))
        await #expect(throws: AppleFailure.revoked) {
            try await execute("search", f.query, id) { throw AppleFailure.revoked }
        }
        #expect(provider.calls.count == 3)
        #expect(try await execute("search", f.query, id) == .object(["items": .array([])]))
        #expect(provider.calls.count == 4 && provider.calls.last == .search("Example City", addressesOnly: false))
    }

    @Test func twentyFirstApprovedAgentReadStillChecksScopeAndDeliveryIdentity() async throws {
        let registry = AppleServiceRegistry([adapter], session: { .interactive }, permits: { _, _ in true })
        func invoke(_ call: AppleInvocation) async -> AppleResult {
            await registry.invoke(call, workspace: f.workspace, device: f.target, expires: .now.addingTimeInterval(10)) {}
        }
        let source = await invoke(f.selection(["search"]).invocation)
        let id = try #require(source.value?["resourceID"]?.stringValue)
        for _ in 0..<20 {
            let result = await invoke(f.call("search", f.query, id, caller: "agent"))
            try #require(result.value == .object(["items": .array([])]))
        }
        #expect(await invoke(f.call("search", f.query, id, caller: "agent", approve: false)).failure == .unauthorized)
        #expect(await invoke(f.call("search", f.query, id, caller: "agent", generation: UUID())).failure == .unauthorized)
        #expect(provider.calls.count == 20)
        let last = f.call("search", .object(["query": .string("Example Station")]), id, caller: "agent")
        #expect(await invoke(last).value == .object(["items": .array([])]))
        #expect(await invoke(last).failure == .conflict)
        #expect(provider.calls.count == 21 && provider.calls.last == .search("Example Station", addressesOnly: false))
    }

    @Test func deviceRegistryRevalidatesScopeAndPreventsDuplicateDelivery() async throws {
        let registry = AppleServiceRegistry([adapter], session: { .interactive }, permits: { _, _ in true })
        func invoke(_ call: AppleInvocation) async -> AppleResult {
            await registry.invoke(call, workspace: f.workspace, device: f.target, expires: .now.addingTimeInterval(10)) {}
        }
        let source = await invoke(f.selection(["search", "geocode"]).invocation)
        let id = try #require(source.value?["resourceID"]?.stringValue)
        let read = f.call("search", f.query, id, caller: "agent")
        #expect(await invoke(read).value == .object(["items": .array([])]))
        #expect(await invoke(read).failure == .conflict)
        #expect(await invoke(f.call("search", f.query, id, caller: "agent", approve: false)).failure == .unauthorized)
        #expect(await invoke(f.call("search", f.query, id, target: UUID())).failure == .unauthorized)
        #expect(await invoke(f.call("route", f.trip, id)).failure == .unauthorized)
        #expect(provider.calls.count == 1)
    }
}
