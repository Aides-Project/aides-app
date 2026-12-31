import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct DeviceRegistrationTests {
    @Test func repairIsConditionalAndCannotRestoreRevokedAuthority() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        func register(_ device: UUID, proof: String? = nil, stale: UUID? = nil) async throws -> DeviceBoard {
            var call = DeviceCall(.register, workspace: workspace)
            call.localProof = proof
            call.conditionalHostProof = proof == nil ? nil : true
            call.profile = .init(device, alias: "Mac")
            if let stale { call.profile?.samplingID = stale }
            call.profile?.verifiedHost = true
            return try await f.service.deviceCall(call, device: device).board
        }
        func prove(_ device: UUID) throws -> String {
            try f.service.host.createDesktopProof(workspace: workspace, device: device)
        }
        let first = try await register(f.owner, proof: prove(f.owner))
        let initial = try #require(first.profiles.first)
        let stale = UUID()
        try await f.service.store.update { state in state.devices?.host = nil }
        let ordinary = try await register(f.owner, stale: stale)
        #expect(ordinary.host == nil && ordinary.profiles.first?.verifiedHost == true)
        let late = try prove(f.peer)
        let repaired = try await register(f.owner, proof: prove(f.owner), stale: stale)
        #expect(repaired.host == f.owner && repaired.profiles.first?.verifiedHost == true)
        #expect(repaired.profiles.first?.samplingID == initial.samplingID && repaired.profiles.first?.grant == nil)
        #expect((repaired.accessSequence ?? 0) > (ordinary.accessSequence ?? 0))
        #expect(repaired.profiles.first?.folderRevision == initial.folderRevision)
        do {
            _ = try await register(f.peer, proof: late)
            Issue.record("A stale automatic proof replaced the current host.")
        } catch let error as Abort { #expect(error.status == .conflict) }
        await #expect(throws: Abort.self) { try await register(f.peer, proof: late) }
        let fallback = try await register(f.peer)
        #expect(fallback.host == f.owner && fallback.profiles.last?.verifiedHost == false)
        let readback = try await f.service.deviceCall(.init(.poll, workspace: workspace), device: f.owner)
        #expect(readback.board.host == f.owner && readback.board.profiles.count == 2)
        #expect(Set(readback.board.profiles.map(\.samplingID)).count == 2)
        #expect(readback.board.profiles.allSatisfy { $0.online && $0.grant == nil })
    }

    @Test func ordinaryHeartbeatCannotVerifyAnIncompleteLegacyProfile() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        var call = DeviceCall(.register, workspace: workspace)
        call.profile = .init(f.owner, alias: "")
        call.profile?.verifiedHost = true
        try await f.service.store.update { state in
            var board = DeviceBoard()
            board.host = f.owner
            state.devices = board
        }
        let ordinary = try await f.service.deviceCall(call, device: f.owner)
        #expect(ordinary.board.profiles.first?.verifiedHost == false)
        call.localProof = try f.service.host.createDesktopProof(workspace: workspace, device: f.owner)
        call.conditionalHostProof = true
        let verified = try await f.service.deviceCall(call, device: f.owner)
        #expect(verified.board.profiles.first?.verifiedHost == true)
        #expect((verified.board.accessSequence ?? 0) > (ordinary.board.accessSequence ?? 0))
    }

    @Test func historicalProofCannotRedirectAHostRequest() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root, question: "List files on the host")
        let sender = f.pin.deviceID
        let other = PairedDevice(name: "Other")
        f.state.app.devices.append(other)
        var board = DeviceBoard()
        board.profiles = [.init(sender, alias: ""), .init(other.id, alias: "")]
        board.profiles[0].verifiedHost = true
        board.profiles[1].verifiedHost = true
        f.state.devices = board
        let missing = try Policy().resolveTurn(f.pin, text: "List files on the host", selected: nil, cloud: false, in: f.state)
        #expect(missing.host == nil && missing.target == nil && !missing.clarify)
        f.state.devices?.host = other.id
        let turn = try Policy().resolveTurn(f.pin, text: "List files on the host", selected: nil, cloud: false, in: f.state)
        #expect(turn.host == other.id && turn.origin == sender && turn.target == nil && turn.action == nil)
    }
}
