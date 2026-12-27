import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct RemoteProjectEditTransferTests {
    private let setup = RemoteProjectEditRelayTests()

    @Test @MainActor
    func encodedRoundTripKeepsEachMessageBelowTwoMB() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let peer = try await setup.enable(f)
        let grant = try await setup.bind(f, peer)
        let selection = try #require(grant.remoteSelection)
        let input = Data(repeating: 255, count: (3 << 20) + 1)
        let result = Data(repeating: 255, count: (2 << 20) + 5)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let pending = Task {
            try await gateway.sendRemoteEdit(grant: grant, device: f.owner, store: f.service.store,
                                              payload: input) { _, _, _ in }
        }
        defer { pending.cancel() }
        var frames = 0
        func send(_ call: RemoteEditCall) async throws -> RemoteEditReply {
            frames += 1
            let bytes = try JSONEncoder().encode(call)
            #expect(bytes.count < 2_000_000)
            let decoded = try AppJSON.decoder().decode(RemoteEditCall.self, from: bytes)
            let reply = try await f.service.remoteEditDevice(decoded, caller: peer)
            let body = try AppJSON.encoder().encode(reply)
            #expect(body.count < 2_000_000)
            return try JSONDecoder().decode(RemoteEditReply.self, from: body)
        }
        let poll = RemoteEditCall.inventory(peer.workspace, [selection], [selection])
        guard case .job(let job) = try await RemoteEditTransfer.exchange(poll, target: peer.device, send: send) else {
            Issue.record("Missing complete job")
            return
        }
        #expect(job.payload == input)
        let ack = try await RemoteEditTransfer.exchange(.deliver(job.id, result), target: peer.device, send: send)
        #expect(ack == .accepted(job.id))
        #expect(try await pending.value == result)
        #expect(frames == 9)
    }

    @Test func onlyTheCurrentTargetCanAdvanceOneLiveSequence() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let peer = try await setup.enable(f)
        let grant = try await setup.bind(f, peer)
        let selection = try #require(grant.remoteSelection)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let store = f.service.store
        let size = RemoteEditFragment.size
        let pending = Task {
            try await gateway.sendRemoteEdit(grant: grant, device: f.owner, store: store,
                                              payload: Data(count: size + 5)) { _, _, _ in }
        }
        defer { pending.cancel() }
        let poll = RemoteEditCall.inventory(peer.workspace, [selection], [selection])
        guard case .start(let job, let first) = try await f.service.remoteEditDevice(poll, caller: peer) else {
            Issue.record("Missing first frame")
            return
        }
        #expect(job.payload.isEmpty && first.offset == 0 && first.job == job.id)
        let third = try await f.service.pair(code: f.service.host.createInvite(), name: "Peer")
        let other = WorkspaceSession(workspace: peer.workspace, device: third.deviceID,
                                     credential: Host.digest(third.token))
        let next = RemoteEditCall.fetch(job.id, size)
        let permit = RemoteEditCall.permit(job.id, UUID(), String(repeating: "a", count: 64))
        await #expect(throws: (any Error).self) { try await store.deviceEditCall(next, caller: other) }
        for invalid in [RemoteEditCall.fetch(job.id, Int.max), .fetch(UUID(), size), permit, .deliver(job.id, Data())] {
            await #expect(throws: (any Error).self) { try await store.deviceEditCall(invalid, caller: peer) }
        }
        guard case .fragment(let last) = try await store.deviceEditCall(next, caller: peer) else {
            Issue.record("Missing final frame")
            return
        }
        #expect(last.offset == size && last.bytes.count == 5)
        let source = try RemoteEditFragment.Source(job: job.id, data: Data(count: size + 3))
        let upload = RemoteEditCall.upload(try source.fragment(at: 0))
        let finish = RemoteEditCall.upload(try source.fragment(at: size))
        for invalid in [next, finish, .deliver(job.id, Data(count: size + 1))] {
            await #expect(throws: (any Error).self) { try await store.deviceEditCall(invalid, caller: peer) }
        }
        #expect(try await store.deviceEditCall(upload, caller: peer) == .progress(job.id, size))
        for invalid in [upload, permit, .deliver(job.id, Data())] {
            await #expect(throws: (any Error).self) { try await store.deviceEditCall(invalid, caller: peer) }
        }
        await #expect(throws: (any Error).self) { try await store.deviceEditCall(finish, caller: other) }
        _ = try await f.service.setProjectEditFolder(grant.project, change: .init(area: grant.area, target: f.peer,
            previous: grant.binding.revision, ticket: nil, access: nil, remove: true), device: f.owner)
        await #expect(throws: (any Error).self) { try await store.deviceEditCall(finish, caller: peer) }
        await #expect(throws: (any Error).self) { try await pending.value }
        let relay = await store.snapshot().context.remoteEdits
        #expect(throws: ProjectIO.self) { try relay.result(job.id) }
    }
}
