import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ResourceChoiceExecutionTests {
    @Test func serverExecutionIsIndependentOfDesktopPresenceAndFolderSelection() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        var registration = DeviceCall(.register, workspace: workspace)
        registration.profile = .init(f.owner, alias: "Studio")
        registration.profile?.verifiedHost = true
        _ = try await f.service.deviceCall(registration, device: f.owner)
        let unverified = await f.service.store.snapshot()
        #expect(throws: Abort.self) { try ResourceChoice.executionHost(for: f.peer, in: unverified) }

        registration.localProof = try f.service.host.createDesktopProof(workspace: workspace, device: f.owner)
        _ = try await f.service.deviceCall(registration, device: f.owner)
        try await f.service.store.update { state in
            state.devices?.profiles[0].lastSeen = .now.addingTimeInterval(-600)
        }
        let state = await f.service.store.snapshot()
        let profile = try #require(state.devices?.profiles.first)
        #expect(!profile.online && profile.grant == nil && profile.folderRequest == nil)
        #expect(state.devices?.profiles.contains { $0.id == f.peer } == false)
        for device in [f.owner, f.peer] {
            #expect(try ResourceChoice.executionHost(for: device, in: state) == f.owner)
        }
        #expect(throws: Abort.self) { try ResourceChoice.host(f.peer, in: state) }
        _ = try await f.service.revoke(f.owner, deviceID: f.peer)
        let revoked = await f.service.store.snapshot()
        #expect(throws: Abort.self) { try ResourceChoice.executionHost(for: f.peer, in: revoked) }
    }

    @Test func requesterAndReviewerMayDifferButRevokedOrStalePairingsFail() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let reviewer = try await f.service.pair(code: f.service.host.createInvite(), name: "Reviewer")
        let state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let session = WorkspaceSession(workspace: workspace, device: reviewer.deviceID,
                                       credential: Host.digest(reviewer.token))
        try WorkspaceSession.$current.withValue(session) {
            try session.validate(in: state)
            #expect(try ResourceChoice.executionHost(for: f.peer, in: state) == f.owner)
        }
        let stale = WorkspaceSession(workspace: workspace, device: f.peer, credential: session.credential)
        WorkspaceSession.$current.withValue(stale) {
            #expect(throws: Abort.self) { try ResourceChoice.executionHost(for: f.peer, in: state) }
        }
        _ = try await f.service.revoke(f.peer, deviceID: reviewer.deviceID)
        let revoked = await f.service.store.snapshot()
        #expect(throws: Abort.self) { try ResourceChoice.executionHost(for: f.peer, in: revoked) }
        #expect(try ResourceChoice.executionHost(for: reviewer.deviceID, in: revoked) == f.owner)
    }

    @Test func inconsistentOrUnsupportedExecutionIdentitiesFailClosed() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let state = await f.service.store.snapshot()
        func denied(_ change: (inout ServerState) -> Void) {
            var altered = state
            change(&altered)
            #expect(throws: Abort.self) { try ResourceChoice.executionHost(for: f.peer, in: altered) }
        }
        #expect(throws: Abort.self) { try ResourceChoice.executionHost(for: UUID(), in: state) }
        denied { $0.workspaceID = nil }
        denied { $0.devices?.host = nil }
        denied { $0.devices?.host = f.peer }
        denied { $0.devices?.profiles[0].verifiedHost = false }
        denied { $0.devices?.profiles[0].version = 2 }
        denied { $0.devices?.profiles.removeFirst() }
        denied { $0.devices?.profiles.append(.init(f.owner, alias: "Duplicate")) }
        for id in [f.owner, f.peer] {
            denied { $0.app.devices.removeAll { $0.id == id } }
            denied { $0.tokenOwners = $0.tokenOwners.filter { $0.value != id } }
        }
    }

    @Test func sharedProjectChoicesAreEquivalentButTicketsStayPrivate() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        var query = try await f.projectChoice()
        query["op"] = .string("available")
        let onHost = try await f.chooseResource(query, device: f.owner)
        let onPeer = try await f.chooseResource(query, device: f.peer)
        #expect(onPeer == onHost)
        query["reuse"] = try #require(onHost["items"]?.list.first?["reuse"])
        query["op"] = .string("start")
        for (caller, other) in [(f.peer, f.owner), (f.owner, f.peer)] {
            let ticket = try await f.chooseResource(query, device: caller)
            #expect(ticket["requester"] == .id(caller) && ticket["target"] == .id(f.owner))
            #expect(ticket["status"] == .string("ready"))
            let status: [String: CJ] = ["op": .string("status"), "id": try #require(ticket["id"])]
            #expect(try await f.chooseResource(status, device: caller) == ticket)
            await #expect(throws: Abort.self) { try await f.chooseResource(status, device: other) }
        }
    }
}
