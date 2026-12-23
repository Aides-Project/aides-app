#if DEBUG
import AidesCore
import Foundation
@testable import AidesDesktop

/// A synthetic adapter on the real desktop service loop, HTTPS client and pairing.
/// Exercise a slow response so both the heartbeat and final recheck go over TLS.
@MainActor
final class PairedApplePeer {
    private var bridge: AppleDesktopBridge?
    private var completed = false
    private var checked = 0
    private var disconnected = false

    func run(_ client: ServerClient, workspace: UUID) async throws -> ComponentJSON {
        guard let device = client.credential?.deviceID else { throw AppleFailure.unauthorized }
        let probe = AppleAdapterProbe()
        probe.behavior = { request in
            try await Task.sleep(for: .milliseconds(2400))
            try await request.check()
            return .object(["target": .string(device.uuidString), "origin": .string(request.invocation.origin.uuidString),
                            "operation": .string(request.invocation.operation)])
        }
        let registry = AppleServiceRegistry([probe], session: { .interactive }, permits: { _, _ in true })
        let bridge = AppleDesktopBridge(workspace: workspace, device: device, registry: registry, connected: { true }) {
            [weak self] call in
            let response: AppleBridgeReply = try await client.post(["apple-bridge"], body: call)
            if call.action == .disconnect { self?.disconnected = true }
            if call.action == .complete { self?.completed = true }
            if call.action == .check { self?.checked += 1 }
            return response
        }
        self.bridge = bridge
        bridge.start()
        for _ in 0..<170 {
            if completed {
                guard probe.calls.count == 1, checked >= 5, let call = probe.calls.first else { throw AppleFailure.invalid }
                return .string(call.invocation.operation)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AppleFailure.timeout
    }

    func stop() async throws {
        bridge?.stop()
        // The production bridge sends disconnect asynchronously. Keep the
        // private TLS session alive until its server acknowledgement arrives.
        for _ in 0..<100 {
            if disconnected { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw AppleFailure.timeout
    }
}
#endif
