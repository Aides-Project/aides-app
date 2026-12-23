import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleDesktopBridgeTests {
    @MainActor private final class Peer {
        let workspace = UUID()
        let device = UUID()
        let ticket = UUID()
        let lease = UUID()
        let probe = AppleAdapterProbe()
        var session: AppleSession = .interactive
        var connected = true
        var offer = true
        var expired = false
        var forgedLease = false
        var incompatible = false
        var revokeOnCheck = false
        var missAcknowledgement = false
        var calls: [AppleBridgeCall] = []
        var expires = Date.now.addingTimeInterval(15)
        var result: AppleResult? { calls.first { $0.action == .complete }?.result }

        func bridge() -> AppleDesktopBridge {
            let registry = AppleServiceRegistry([probe], session: { self.session }, permits: { _, _ in true })
            return .init(workspace: workspace, device: device, registry: registry,
                         connected: { self.connected }, send: { try self.send($0) })
        }

        private func send(_ call: AppleBridgeCall) throws -> AppleBridgeReply {
            calls.append(call)
            #expect(call.workspace == workspace)
            switch call.action {
            case .register:
                if incompatible { throw AppleDesktopBridge.TransportFailure.incompatible }
                #expect(call.capabilities?.session == session)
                #expect(call.capabilities?.services.first?.profile == probe.profile)
            case .poll:
                if expired {
                    expired = false
                    throw AppleDesktopBridge.TransportFailure.staleSession
                }
                return AppleBridgeReply(ticket: offer ? ticket : nil)
            case .claim:
                offer = false
                #expect(call.ticket == ticket)
                let invocation = AppleInvocation(workspace: workspace, origin: UUID(), host: nil,
                    approver: nil, target: device, area: UUID(), project: nil, component: "test",
                    installation: UUID(), binding: UUID(), generation: UUID(), resource: "opaque",
                    profile: probe.profile, operation: "get", input: .object([:]), mutation: false)
                return AppleBridgeReply(ticket: ticket, lease: lease, invocation: invocation, expires: expires)
            case .check:
                #expect(call.ticket == ticket && call.lease == lease)
                if revokeOnCheck { throw AppleDesktopBridge.TransportFailure.staleSession }
                return AppleBridgeReply(ticket: ticket, lease: forgedLease ? UUID() : lease, expires: expires)
            case .complete:
                #expect(call.ticket == ticket && call.lease == lease)
                if missAcknowledgement { throw AppleDesktopBridge.TransportFailure.staleSession }
            case .disconnect: break
            }
            return .init()
        }
    }

    private func eventually(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<250 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Desktop did not reach the expected state")
    }

    @Test func consumesOneOfferAndDoesNotReplayLostAcknowledgement() async throws {
        let peer = Peer()
        let bridge = peer.bridge()
        defer { bridge.stop() }
        peer.missAcknowledgement = true
        #expect(try await bridge.poll())
        try await eventually { peer.result != nil }
        #expect(peer.result?.value == .object([:]))
        #expect(peer.calls.map(\.action) == [.register, .poll, .claim, .check, .check, .check, .complete])
        #expect(Set(peer.calls.map(\.session)).count == 1)
        #expect(try await !bridge.poll())
        #expect(peer.probe.calls.count == 1)
        peer.session = .locked
        _ = try await bridge.poll()
        #expect(peer.calls.last?.capabilities?.session == .locked)
        #expect(peer.probe.closed)
        peer.session = .interactive
        peer.offer = true
        #expect(try await bridge.poll())
        try await eventually { peer.probe.calls.count == 2 }
    }

    @Test func alteredLeaseRefusesDeliveryBeforeInvokingService() async throws {
        let peer = Peer()
        peer.forgedLease = true
        let bridge = peer.bridge()
        defer { bridge.stop() }
        #expect(try await bridge.poll())
        try await eventually { peer.result != nil }
        #expect(peer.result?.failure == .revoked)
        #expect(peer.probe.calls.isEmpty)
    }

    @Test func workspaceChangeCancelsRunningLeaseAndDropsLateCallback() async throws {
        let peer = Peer()
        var callback: CheckedContinuation<ComponentJSON, Never>?
        peer.probe.behavior = { _ in await withCheckedContinuation { callback = $0 } }
        let bridge = peer.bridge()
        #expect(try await bridge.poll())
        try await eventually { callback != nil }
        peer.connected = false
        bridge.stop()
        callback?.resume(returning: .object(["sample": .string("stale")]))
        try await eventually { peer.calls.contains { $0.action == .disconnect } }
        #expect(peer.probe.closed)
        #expect(peer.result == nil)
        #expect(try await !bridge.poll())
        let request = try #require(peer.probe.calls.first)
        await #expect(throws: AppleFailure.revoked) { try await request.check() }
    }

    @Test func heartbeatAbortsAfterRevocation() async throws {
        let peer = Peer()
        var cancelled = false
        peer.probe.behavior = { [weak peer] _ in
            // The probe records a call before awaiting its entry check.
            // Revoke only once that check succeeds, so the heartbeat observes it.
            peer?.revokeOnCheck = true
            defer { cancelled = Task.isCancelled }
            try await Task.sleep(for: .seconds(20))
            return .object([:])
        }
        let bridge = peer.bridge()
        defer { bridge.stop() }
        _ = try await bridge.poll()
        try await eventually { cancelled }
        #expect(peer.calls.filter { $0.action == .check }.count == 3)
        #expect(peer.result == nil)
    }

    @Test func deadlineStopsSlowServiceBeforeItsNextHeartbeat() async throws {
        let peer = Peer()
        peer.expires = .now.addingTimeInterval(0.5)
        var cancelled = false
        peer.probe.behavior = { _ in
            defer { cancelled = Task.isCancelled }
            try await Task.sleep(for: .seconds(20))
            return .object([:])
        }
        let bridge = peer.bridge()
        defer { bridge.stop() }
        _ = try await bridge.poll()
        try await eventually { cancelled }
        #expect(peer.calls.filter { $0.action == .check }.count == 2)
        #expect(peer.result == nil)
    }

    @Test func incompatibleServerStopsWithoutReadingResources() async throws {
        let peer = Peer()
        peer.incompatible = true
        let bridge = peer.bridge()
        bridge.start()
        try await eventually { peer.probe.closed }
        #expect(peer.probe.calls.isEmpty && peer.probe.selections.isEmpty)
        #expect(peer.calls.filter { $0.action == .register }.count == 1)
    }

    @Test func serverRestartUsesFreshSession() async throws {
        let peer = Peer()
        peer.expired = true
        let bridge = peer.bridge()
        defer { bridge.stop() }
        bridge.start()
        try await eventually { peer.result != nil }
        let registrations = peer.calls.filter { $0.action == .register }
        #expect(Set(registrations.map(\.session)).count == 2)
        #expect(peer.probe.calls.count == 1)
        #expect(peer.result?.value == .object([:]))
    }
}
