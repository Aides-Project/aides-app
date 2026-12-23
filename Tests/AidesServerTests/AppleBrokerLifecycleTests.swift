import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

private struct BridgeFixture: Sendable {
    let operation: OperationFixture
    let broker: AppleBroker
    let workspace: UUID
    let session = UUID()
    var store: StateStore<ServerState> { operation.service.store }

    init(lifetime: Duration = .seconds(12)) async throws {
        operation = try await OperationFixture()
        workspace = try #require(await operation.service.store.snapshot().workspaceID)
        broker = AppleBroker(lifetime: lifetime)
    }

    func register(_ session: UUID? = nil, on device: UUID? = nil,
                  interaction: AppleSession = .interactive, access: AppleAccess = .authorized) async throws {
        let caps = AppleCapabilities(os: "15.0", version: "0.8.1", session: interaction,
            services: [.init(profile: "apple.calendar", access: access, operations: ["create", "list"])])
        _ = try await broker.receive(.init(.register, workspace: workspace, session: session ?? self.session,
                                          capabilities: caps), from: device ?? operation.peer, in: store)
    }

    func dispatch(to target: UUID? = nil, writing: Bool = false, timeout: TimeInterval = 10,
                  picker: Bool = false, approver: UUID? = nil) -> Task<CJ, Error> {
        Task {
            let area = try #require(operation.project.areaID)
            let job = AppleInvocation(workspace: workspace, origin: operation.owner, host: nil,
                approver: approver ?? (writing ? operation.owner : nil), target: target ?? operation.peer,
                area: area, project: operation.project.id, component: "fixture", installation: UUID(),
                binding: UUID(), generation: UUID(), resource: picker ? "" : "opaque", profile: "apple.calendar",
                operation: picker ? "selectSource" : (writing ? "create" : "list"),
                input: picker ? .object(["actions": .array([.string("create")])]) : .object([:]),
                mutation: writing, authorization: picker)
            return try await broker.execute(job, in: store, timeout: timeout) { state in
                try state.requireArea(job.area)
            }
        }
    }

    @discardableResult
    func send(_ action: AppleBridgeCall.Action, _ ticket: AppleBridgeReply? = nil,
              to target: UUID? = nil, result: AppleResult? = nil) async throws -> AppleBridgeReply {
        try await broker.receive(.init(action, workspace: workspace, session: session, ticket: ticket?.ticket,
                                       lease: ticket?.lease, result: result),
                                 from: target ?? operation.peer, in: store)
    }

    func claim(on target: UUID? = nil) async throws -> AppleBridgeReply {
        for _ in 0..<150 {
            let offer = try await send(.poll, to: target)
            if offer.ticket != nil { return try await send(.claim, offer, to: target) }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AppleFailure.timeout
    }
}

struct AppleBrokerLifecycleTests {
    @Test func lockedHeadlessLimitedAndSilentTargetsAreNotInterchangeable() async throws {
        let f = try await BridgeFixture(lifetime: .milliseconds(500))
        defer { f.operation.cleanup() }
        try await f.register(on: f.operation.owner)
        await #expect(throws: AppleFailure.offline) { try await f.dispatch().value }
        try await f.register(interaction: .locked)
        await #expect(throws: AppleFailure.locked) { try await f.dispatch().value }
        try await f.register(interaction: .headless)
        await #expect(throws: AppleFailure.headless) { try await f.dispatch().value }
        try await f.register(access: .denied)
        await #expect(throws: AppleFailure.unauthorized) { try await f.dispatch().value }
        try await f.register(access: .writeOnly)
        await #expect(throws: AppleFailure.unauthorized) { try await f.dispatch().value }
        try await f.register(access: .notDetermined)
        await #expect(throws: AppleFailure.unauthorized) { try await f.dispatch().value }
        let picker = f.dispatch(picker: true)
        let ticket = try await f.claim()
        #expect(ticket.invocation?.authorization == true)
        try await f.send(.check, ticket)
        try await f.send(.complete, ticket, result: .init(failure: .cancelled))
        await #expect(throws: AppleFailure.cancelled) { try await picker.value }
        try await Task.sleep(for: .milliseconds(550))
        #expect(await f.broker.devices(in: f.store).isEmpty)
        await #expect(throws: Abort.self) { try await f.send(.poll) }
    }

    @Test func capabilityRestorationCannotReviveAnInterruptedTicket() async throws {
        let f = try await BridgeFixture()
        defer { f.operation.cleanup() }
        try await f.register()
        let task = f.dispatch()
        let ticket = try await f.claim()
        for access in [AppleAccess.denied, .authorized] {
            let caps = AppleCapabilities(os: "15.0", version: "0.8.1", session: .interactive,
                services: [.init(profile: "apple.calendar", access: access, operations: ["create", "list"])])
            _ = try await f.broker.receive(.init(.poll, workspace: f.workspace, session: f.session, capabilities: caps),
                                           from: f.operation.peer, in: f.store)
        }
        await #expect(throws: Abort.self) { try await f.send(.check, ticket) }
        await #expect(throws: AppleFailure.unauthorized) { try await task.value }
    }

    @Test func ordinaryDevicePollsCannotRenewAStalledLease() async throws {
        let f = try await BridgeFixture(lifetime: .seconds(1))
        defer { f.operation.cleanup() }
        try await f.register()
        let task = f.dispatch(writing: true)
        let ticket = try await f.claim()
        try await f.send(.check, ticket)
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(200))
            try await f.send(.poll)
        }
        await #expect(throws: AppleFailure.unknown) { try await task.value }
        await #expect(throws: Abort.self) { try await f.send(.complete, ticket, result: .init(value: .object([:]))) }
        #expect(await f.broker.devices(in: f.store).count == 1)
    }

    @Test func disconnectAndReconnectCannotRetargetOrReviveAWrite() async throws {
        let f = try await BridgeFixture()
        defer { f.operation.cleanup() }
        try await f.register()
        let first = f.dispatch(writing: true)
        let ticket = try await f.claim()
        try await f.send(.check, ticket)
        try await f.send(.disconnect)
        try await f.register()
        await #expect(throws: AppleFailure.unknown) { try await first.value }
        await #expect(throws: Abort.self) { try await f.send(.complete, ticket, result: .init(value: .object([:]))) }
        #expect(try await f.send(.poll).ticket == nil)
        let second = f.dispatch(writing: true)
        _ = try await f.claim()
        try await f.register(UUID())
        await #expect(throws: AppleFailure.offline) { try await second.value }
        await #expect(throws: Abort.self) { try await f.send(.disconnect) }
        #expect(await f.broker.devices(in: f.store).count == 1)
    }

    @Test func revokingOneResourceOrApproverDoesNotCancelAnotherDevice() async throws {
        let f = try await BridgeFixture()
        defer { f.operation.cleanup() }
        let service = f.operation.service
        let approver = try await service.pair(code: service.host.createInvite(), name: "Review").deviceID
        try await f.register()
        try await f.register(on: f.operation.owner)
        let first = f.dispatch(writing: true, approver: approver)
        let unrelated = f.dispatch(to: f.operation.owner)
        let a = try await f.claim()
        let b = try await f.claim(on: f.operation.owner)
        try await f.send(.check, a)
        try await f.send(.check, b, to: f.operation.owner)
        _ = try await service.revoke(approver, deviceID: f.operation.owner)
        await #expect(throws: Abort.self) { try await f.send(.complete, a, result: .init(value: .object([:]))) }
        try await f.send(.complete, b, to: f.operation.owner, result: .init(value: .object([:])))
        await #expect(throws: AppleFailure.unknown) { try await first.value }
        #expect(try await unrelated.value == .object([:]))

        let read = f.dispatch()
        let stale = try await f.claim()
        try await f.store.update { state in state.app.areas = []; state.revise() }
        await #expect(throws: Abort.self) { try await f.send(.check, stale) }
        await #expect(throws: AppleFailure.revoked) { try await read.value }
    }

    @Test func distinguishesPreflightTimeoutCancellationPartialAndUnconfirmedMutation() async throws {
        let f = try await BridgeFixture()
        defer { f.operation.cleanup() }
        try await f.register()
        await #expect(throws: AppleFailure.timeout) { try await f.dispatch(timeout: 0.1).value }
        let read = f.dispatch()
        let ticket = try await f.claim()
        read.cancel()
        await #expect(throws: Abort.self) { try await f.send(.check, ticket) }
        await #expect(throws: AppleFailure.cancelled) { try await read.value }
        for failure in [AppleFailure.partial, .timeout] {
            let task = f.dispatch(writing: true)
            let lease = try await f.claim()
            try await f.send(.check, lease)
            try await f.send(.complete, lease, result: .init(failure: failure))
            await #expect(throws: failure == .partial ? AppleFailure.partial : AppleFailure.unknown) { try await task.value }
        }
        let interrupted = f.dispatch(writing: true)
        try await f.send(.check, f.claim())
        interrupted.cancel()
        await #expect(throws: AppleFailure.unknown) { try await interrupted.value }
    }
}
