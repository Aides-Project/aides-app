#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private extension DecisionPeer {
    func bridge(_ call: AppleBridgeCall, status: Int = 200) throws -> AppleBridgeReply {
        let response = try send("apple-bridge", .encoding(call))
        try #require(response["status"] == .int(status))
        if status != 200 { return AppleBridgeReply() }
        return try AppJSON.decoder().decode(AppleBridgeReply.self, from: JSONEncoder().encode(response["value"]))
    }
}

struct AppleBrokerHTTPTests {
    /// Two real independent processes, invite redemption, paired bearer, local
    /// host proof and HTTP routes. The framework adapter output is synthetic.
    @Test func onlyThePairedTargetCanClaimCheckAndComplete() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let workspace = try #require(await store.snapshot().workspaceID)
        var request = DeviceCall(.register, workspace: workspace)
        request.profile = DeviceProfile(f.owner, alias: "Host", enabled: false)
        request.localProof = try f.service.host.createDesktopProof(workspace: workspace, device: f.owner)
        let proof = try await f.service.deviceCall(request, device: f.owner)
        try #require(proof.board.host == f.owner)
        try await PairedDecisionHTTPTests().exchange(f.service) { left, right, origin, target in
            // Even a collision of the client session nonce cannot cross identities.
            let session = UUID()
            let caps = AppleCapabilities(os: "15.1.0", version: "0.8.1", session: .interactive,
                services: [.init(profile: "apple.calendar", access: .authorized, version: "1.0", operations: ["create"])])
            let register = AppleBridgeCall(.register, workspace: workspace, session: session, capabilities: caps)
            let poll = AppleBridgeCall(.poll, workspace: workspace, session: session)
            _ = try await left.bridge(register)
            _ = try await right.bridge(register)
            let discovery = try await left.send("apple-devices", .encoding(AppleDiscovery(workspace: workspace)))
            let visible = try #require(discovery["value"]?.arrayValue)
            #expect(Set(visible.compactMap { $0["device"]?.uuid }) == [origin, target])
            #expect(visible.allSatisfy { $0["capabilities"]?["version"] == .string("0.8.1") })
            _ = try await right.bridge(.init(.poll, workspace: UUID(), session: session), status: 403)
            _ = try await right.bridge(.init(.poll, workspace: workspace, session: UUID()), status: 409)

            let job = AppleInvocation(workspace: workspace, origin: origin, host: f.owner, approver: f.peer,
                target: target, area: try #require(f.project.areaID), project: f.project.id, component: "fixture",
                installation: UUID(), binding: UUID(), generation: UUID(), resource: "opaque", profile: "apple.calendar",
                operation: "create", input: .object(["title": .string("Synthetic")]), mutation: true)
            let operation = Task {
                try await AppleBroker.shared.execute(job, in: store, timeout: 10) { state in
                    try state.requireArea(job.area)
                }
            }
            defer { operation.cancel() }
            var offer: AppleBridgeReply?
            for _ in 0..<100 {
                let reply = try await right.bridge(poll)
                if reply.ticket != nil { offer = reply; break }
                try await Task.sleep(for: .milliseconds(15))
            }
            let id = try #require(offer?.ticket)
            #expect(offer?.invocation == nil)
            #expect(try await left.bridge(poll).ticket == nil)
            let claim = AppleBridgeCall(.claim, workspace: workspace, session: session, ticket: id)
            _ = try await left.bridge(claim, status: 409)
            let delivery = try await right.bridge(claim)
            let lease = try #require(delivery.lease)
            #expect(delivery.invocation == job)
            #expect(delivery.expires != nil)
            _ = try await right.bridge(claim, status: 409)
            let answer = CJ.object(["verified": .bool(true)])
            let receipt = AppleBridgeCall(.complete, workspace: workspace, session: session, ticket: id,
                                          lease: lease, result: .init(value: answer))
            _ = try await right.bridge(receipt, status: 409)
            _ = try await right.bridge(.init(.check, workspace: workspace, session: session, ticket: id, lease: UUID()),
                                       status: 409)
            let check = AppleBridgeCall(.check, workspace: workspace, session: session, ticket: id, lease: lease)
            _ = try await right.bridge(check)
            _ = try await left.bridge(receipt, status: 409)
            _ = try await right.bridge(receipt)
            _ = try await right.bridge(receipt, status: 409)
            #expect(try await operation.value == answer)
            await #expect(throws: AppleFailure.conflict) {
                try await AppleBroker.shared.execute(job, in: store) { _ in }
            }
            _ = try await f.service.revoke(target, deviceID: origin)
            _ = try await right.bridge(check, status: 401)
            #expect(try await left.bridge(poll).ticket == nil)
            #expect(await AppleBroker.shared.devices(in: store).map(\.device) == [origin])
        }
    }
}
#endif
