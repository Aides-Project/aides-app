import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DeviceFamilyRelayTests {
    @Test func registrationPollingAndReopeningPreserveTheReportedFamilyByID() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let host = fixture.owner, peer = fixture.peer
        let service = fixture.service
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let poll = DeviceCall(.poll, workspace: workspace)

        func read(_ service: AidesService, as id: UUID) async throws -> DeviceBoard {
            let reply = try await service.deviceCall(poll, device: id)
            return try JSONDecoder().decode(DeviceReply.self, from: JSONEncoder().encode(reply)).board
        }
        func announce(_ id: UUID, _ family: DeviceDescription.Family?, proof: String? = nil) async throws {
            var call = DeviceCall(.register, workspace: workspace)
            call.localProof = proof
            call.profile = .init(id, alias: "MacBook", description: family.map { .init(family: $0) })
            _ = try await service.deviceCall(call, device: id)
        }

        let cold = try await read(service, as: peer)
        #expect(cold.host == nil && cold.profiles.isEmpty)
        try await announce(peer, nil)
        let legacy = try await read(service, as: host)
        #expect(legacy.uniqueProfile(peer)?.description == nil)
        try await announce(host, .studio, proof: service.host.createDesktopProof(workspace: workspace, device: host))
        try await announce(peer, .mini)
        let hostView = try await read(service, as: host)
        let peerView = try await read(service, as: peer)
        #expect(hostView.uniqueProfile(peer)?.description?.family == .mini)
        #expect(peerView.host == host && peerView.uniqueProfile(host)?.description?.family == .studio)
        #expect(peerView.uniqueProfile(peer)?.verifiedHost == false)
        #expect(peerView.uniqueProfile(host)?.alias == peerView.uniqueProfile(peer)?.alias)
        // An older heartbeat can omit the description. Neither that nor going
        // offline should replace either member's last known hardware.
        try await announce(peer, nil)
        try await service.store.update { state in
            if let index = state.devices?.uniqueProfileIndex(host) {
                state.devices?.profiles[index].lastSeen = .distantPast
            }
        }
        let reopened = try await AidesService(host: service.host)
        let result = try await read(reopened, as: peer)
        #expect(result.host == host && result.uniqueProfile(host)?.online == false)
        #expect(result.uniqueProfile(host)?.description?.family == .studio)
        #expect(result.uniqueProfile(peer)?.description?.family == .mini)
        #expect(result.profiles.allSatisfy { $0.grant == nil })
    }
}
