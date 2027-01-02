import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
final class AppleAdapterProbe: AppleServiceAdapter {
    let profile: String
    var access: AppleAccess = .authorized
    var operations: [String] = ["get", "create", "list"]
    var probes = 0
    var delay: Duration?
    var selections = [[String]]()
    var calls = [AppleServiceRequest]()
    var selection = AppleSourceSelection(resourceID: "opaque", label: "Sample")
    var closed = false
    var behavior: @MainActor (AppleServiceRequest) async throws -> ComponentJSON = { _ in .object([:]) }

    init(_ profile: String = "apple.calendar") { self.profile = profile }
    func status() async -> AppleServiceStatus {
        probes += 1
        if let delay { try? await Task.sleep(for: delay) }
        return AppleServiceStatus(profile: profile, access: access, version: "3.0", operations: operations)
    }
    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        selections.append(request.actions)
        try await request.check()
        return selection
    }
    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        calls.append(request)
        try await request.check()
        return try await behavior(request)
    }
    func disconnect() { closed = true }
}

@MainActor
struct AppleServiceRegistryTests {
    private let workspace = UUID()
    private let device = UUID()
    private let probe = AppleAdapterProbe()

    private func make(_ operation: String = "get", input: ComponentJSON = .object([:]),
                      mutation: Bool = false, approver: UUID? = nil, caller: String = "view",
                      resource: String = "opaque", authorization: Bool = false) -> AppleInvocation {
        .init(workspace: workspace, origin: UUID(), host: nil, approver: approver, target: device, area: UUID(),
              project: nil, component: "test", installation: UUID(), binding: UUID(), generation: UUID(),
              resource: resource, profile: probe.profile, operation: operation, input: input, mutation: mutation,
              authorization: authorization, caller: caller)
    }

    private func registry(_ state: AppleSession = .interactive) -> AppleServiceRegistry {
        AppleServiceRegistry([probe], session: { state }, permits: { _, _ in true })
    }

    private func run(_ adapter: AppleServiceRegistry, _ call: AppleInvocation) async -> AppleResult {
        await adapter.invoke(call, workspace: workspace, device: device, expires: .now.addingTimeInterval(30)) {}
    }

    /// Exercise the actual WindowServer session without requesting TCC or
    /// opening any user resource. Set the expected state before the run.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_APPLE_EXPECT_SESSION"] != nil))
    func nativeWindowServerStateGatesTheSyntheticService() async throws {
        let expected = try #require(AppleSession(rawValue:
            ProcessInfo.processInfo.environment["AIDES_APPLE_EXPECT_SESSION"] ?? ""))
        let native = AppleServiceRegistry([probe], permits: { _, _ in true })
        #expect(try await native.capabilities().session == expected)
        let result = await run(native, make())
        switch expected {
        case .interactive: #expect(result.value == .object([:]))
        case .locked: #expect(result.failure == .locked)
        case .headless: #expect(result.failure == .headless)
        }
        #expect(probe.calls.count == (expected == .interactive ? 1 : 0))
        #expect(probe.selections.isEmpty)
    }

    @Test func reportsOnlySupportedAndSignedOperationsWithoutPromptingOrReading() async throws {
        probe.operations = ["list", "create", "create", "forged"]
        let services = AppleServiceRegistry([probe, AppleAdapterProbe("apple.forged")],
                                            session: { .locked }, permits: { _, op in op != "list" })
        let caps = try await services.capabilities()
        #expect(caps.session == .locked)
        #expect(caps.version == AidesVersion.current)
        #expect(caps.services == [.init(profile: probe.profile, access: .authorized,
                                       version: "3.0", operations: ["create"])])
        let denied = AppleServiceRegistry([probe], session: { .interactive }, permits: { _, _ in false })
        #expect(try await denied.capabilities().services.first?.access == .unavailable)
        #expect(await run(denied, make()).failure == .unavailable)
        let duplicate = AppleServiceRegistry([probe, probe])
        #expect(try await duplicate.capabilities().services.isEmpty)
        #expect(probe.probes == 1 && probe.calls.isEmpty && probe.selections.isEmpty)
    }

    @Test func stalledDiscoveryCannotBlockUnrelatedServices() async throws {
        let slow = AppleAdapterProbe("apple.dictionary")
        slow.operations = ["lookup"]
        slow.delay = .seconds(15)
        let registry = AppleServiceRegistry([slow, probe], session: { .interactive }, permits: { _, _ in true })
        let caps = try await registry.capabilities()
        #expect(caps.services.first { $0.profile == slow.profile }?.access == .unavailable)
        #expect(caps.services.first { $0.profile == probe.profile }?.access == .authorized)
        #expect(await run(registry, make()).value == .object([:]))
    }

    @Test func rejectsReplaysCrossDeviceAndUnscopedWork() async throws {
        let r = registry()
        let call = make()
        let elsewhere = await r.invoke(call, workspace: workspace, device: UUID(), expires: .distantFuture) {}
        let stale = await r.invoke(call, workspace: UUID(), device: device, expires: .distantFuture) {}
        #expect(elsewhere.failure == .unauthorized && stale.failure == .unauthorized)
        #expect(await run(r, call).value == .object([:]))
        #expect(await run(r, call).failure == .conflict)
        for bad in [make("create"), make("create", mutation: true), make(caller: "widget"),
                    make(resource: "file:///not-allowed"), make(input: .object(["resource": .string("apple")])),
                    make(input: .object(["nested": .object(["command": .string("forbidden")])]))] {
            #expect(await run(r, bad).failure == .invalid)
        }
        #expect(await run(r, make("delete", mutation: true, approver: UUID())).failure == .unsupported)
        #expect(probe.calls.count == 1)
        let finished = try #require(probe.calls.first)
        await #expect(throws: AppleFailure.revoked) { try await finished.check() }
    }

    @Test func authorizationDispatchIsSeparateAndRejectsInvalidIdentifiers() async throws {
        let r = registry()
        probe.access = .notDetermined
        #expect(await run(r, make()).failure == .unauthorized)
        func select(_ actions: [String]) -> AppleInvocation {
            make("selectSource", input: .object(["actions": .array(actions.map(ComponentJSON.string))]),
                 resource: "", authorization: true)
        }
        for actions in [[], ["get", "get"], ["bogus"]] {
            #expect(await run(r, select(actions)).failure == .invalid)
        }
        let output = await run(r, select(["get", "create"]))
        #expect(output.value == .object(["resourceID": .string("opaque"), "label": .string("Sample")]))
        probe.selection = .init(resourceID: "/blocked", label: "Sample")
        #expect(await run(r, select(["get"])).failure == .invalid)
        #expect(probe.calls.isEmpty && probe.selections == [["get", "create"], ["get"]])
    }

    @Test func locksAndPermissionChangesPreventDelivery() async throws {
        #expect(await run(registry(.locked), make()).failure == .locked)
        #expect(await run(registry(.headless), make()).failure == .headless)
        let r = registry()
        probe.access = .writeOnly
        #expect(await run(r, make()).failure == .unauthorized)
        probe.behavior = { [weak probe] _ in probe?.access = .denied; return .object([:]) }
        #expect(await run(r, make("create", mutation: true, approver: UUID())).failure == .unknown)
        #expect(await run(r, make()).failure == .unauthorized)
        probe.access = .authorized
        #expect(await run(r, make()).failure == .unauthorized)
        #expect(probe.calls.count == 2)
        r.disconnect()
        #expect(probe.closed)
        #expect(await run(r, make()).failure == .revoked)
    }

    @Test func boundsResultsAndPreservesPartialFailures() async {
        let r = registry()
        probe.behavior = { _ in .object(["data": .string(String(repeating: "A", count: 1 << 20))]) }
        #expect(await run(r, make()).failure == .tooLarge)
        probe.behavior = { _ in .null }
        #expect(await run(r, make()).failure == .invalid)
        probe.behavior = { _ in throw AppleFailure.partial }
        #expect(await run(r, make("create", mutation: true, approver: UUID())).failure == .partial)
        probe.behavior = { _ in throw CancellationError() }
        #expect(await run(r, make("create", mutation: true, approver: UUID())).failure == .unknown)
    }

    @Test func refusesOverlapButAcceptsIndependentAgentReadsBeyondNinety() async {
        let r = registry()
        probe.behavior = { _ in
            #expect(await run(r, make()).failure == .busy)
            return .object([:])
        }
        #expect(await run(r, make()).value != nil)
        probe.behavior = { _ in .object([:]) }
        for _ in 1...91 {
            #expect(await run(r, make(caller: "agent")).value != nil)
        }
        #expect(probe.calls.count == 92)
    }

    @Test func fullDeliveryLedgerNeverEvictsAnUnexpiredID() async throws {
        let r = registry()
        func invoke(_ call: AppleInvocation) async -> AppleResult {
            await r.invoke(call, workspace: workspace, device: device, expires: .distantFuture) {}
        }
        let first = make("create", mutation: true, approver: UUID())
        try #require(await invoke(first).value != nil)
        for _ in 1..<512 {
            try #require(await invoke(make()).value != nil)
        }
        #expect(await invoke(make()).failure == .busy)
        #expect(await invoke(first).failure == .conflict)
        #expect(probe.calls.count == 512)
    }
}
