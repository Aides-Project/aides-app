import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FolderPageRelayTests {
    @Test(arguments: [false, true])
    func threeClientsCanBrowseWithoutRepublishingOrInvalidatingPlans(swapped: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let third = try await service.pair(code: service.host.createInvite(), name: "Peer").deviceID
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let target = swapped ? f.peer : f.owner
        let items = (1...130).map {
            FileEntry(String(format: "%03d.txt", $0), stamp: LocalImport.digest(Data(String($0).utf8)))
        }
        for id in [f.owner, f.peer, third] {
            var register = DeviceCall(.register, workspace: workspace)
            register.profile = DeviceProfile(id, alias: "Same", enabled: false)
            register.profile?.folderPaging = true
            register.accessVersion = 1
            _ = try await service.deviceCall(register, device: id)
        }
        let before = await service.store.snapshot()
        let revision = try #require(before.devices?.profiles.first { $0.id == target }?.access?.fileVersion)
        let grant = FolderGrant(version: revision, workspace: workspace, device: target, area: f.chat.areaID,
                                project: f.chat.projectID, label: "Synthetic", listing: Array(items.prefix(64)), more: true)
        var publish = DeviceCall(.access, workspace: workspace)
        publish.edit = .init(.publishFolder, target: target, revision: revision, chat: f.chat, folder: grant)
        let original = try await service.deviceCall(publish, device: target).board
        let originalProfile = try #require(original.profiles.first { $0.id == target })
        let request = NewMessage(text: "Rename file", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: f.chat.id, input: request, deviceID: f.peer)

        func browse(_ offset: Int, chat: UUID? = nil) -> DeviceCall {
            var call = DeviceCall(.browseFolder, workspace: workspace)
            call.pageQuery = .init(grant, chat: chat ?? f.chat.id, offset: offset)
            return call
        }
        func exchange(_ request: DeviceCall, as requester: UUID, changed: Bool = false) async throws -> DeviceReply {
            async let result = service.deviceCall(request, device: requester)
            let poll = DeviceCall(.poll, workspace: workspace)
            let other = try await service.deviceCall(poll, device: third)
            #expect(other.pageProbes == nil && other.page == nil)
            for _ in 0..<100 {
                if let probe = try await service.deviceCall(poll, device: target).pageProbes?.first {
                    let offset = probe.query.offset
                    #expect(probe.requester == requester && probe.query.target == target)
                    var entries = Array(items.dropFirst(offset).prefix(64))
                    if changed { entries[0] = FileEntry(entries[0].name, stamp: String(repeating: "a", count: 64)) }
                    var reply = DeviceCall(.deliverFolderPage, workspace: workspace)
                    reply.pageID = probe.id
                    reply.page = .init(probe: probe, entries: entries, more: offset + 64 < items.count)
                    await #expect(throws: (any Error).self) { try await service.deviceCall(reply, device: third) }
                    _ = try await service.deviceCall(reply, device: target)
                    await #expect(throws: (any Error).self) { try await service.deviceCall(reply, device: target) }
                    return try await result
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            Issue.record("The target received no page request")
            return try await result
        }
        for offset in [-64, 1, 4096, Int.max] {
            await #expect(throws: (any Error).self) { try await service.deviceCall(browse(offset), device: third) }
        }
        await #expect(throws: (any Error).self) { try await service.deviceCall(browse(0, chat: UUID()), device: f.peer) }
        let first = try #require(try await exchange(browse(0), as: f.owner).page)
        let second = try #require(try await exchange(browse(64), as: f.peer).page)
        let last = try #require(try await exchange(browse(128), as: third).page)
        #expect(first.entries.first == items[0] && second.entries.first == items[64] && last.entries.first == items[128])
        #expect(first.more && second.more && !last.more)
        var plan = DeviceCall(.planFromPage, workspace: workspace)
        plan.run = await service.store.snapshot().runs.last?.id
        plan.target = target
        plan.grant = grant.version
        plan.pageID = second.probe.id
        plan.operation = .rename
        plan.source = items[64].name
        plan.name = "New.txt"
        await #expect(throws: (any Error).self) { try await service.deviceCall(plan, device: third) }
        await #expect(throws: (any Error).self) { try await exchange(plan, as: f.peer, changed: true) }
        let preview = try await exchange(plan, as: f.peer)
        let ticket = try #require(preview.board.tickets.last)
        #expect(ticket.status == .pending && ticket.basis.caller == f.peer && ticket.basis.target == target)
        #expect(ticket.basis.steps.first?.source == items[64])
        #expect(ticket.basis.inventoryPage != nil && ticket.basis.inventoryPage != second.probe.id)
        let refreshed = try await exchange(browse(0), as: third)
        #expect(refreshed.board.accessSequence == original.accessSequence)
        #expect(refreshed.board.profiles.first { $0.id == target }?.grant == grant)
        #expect(refreshed.board.tickets.last == ticket)
        var approve = DeviceCall(.decide, workspace: workspace)
        approve.decision = .init(id: ticket.id, fingerprint: ticket.fingerprint, sequence: ticket.sequence, approve: true)
        let approved = try await service.deviceCall(approve, device: third)
        #expect(approved.board.tickets.last?.status == .approved)
        let next = try await exchange(browse(64), as: f.owner)
        #expect(next.board.tickets == approved.board.tickets)
        try await service.store.update { state in
            if let index = state.devices?.profiles.firstIndex(where: { $0.id == target }) {
                state.devices?.profiles[index].lastSeen = .distantPast
            }
        }
        await #expect(throws: (any Error).self) { try await service.deviceCall(browse(64), device: third) }
        var clear = DeviceCall(.access, workspace: workspace)
        clear.edit = .init(.clearFolder, target: target, revision: try #require(originalProfile.access?.fileVersion))
        let revoked = try await service.deviceCall(clear, device: third)
        #expect(revoked.board.tickets.last?.status == .denied)
        await #expect(throws: (any Error).self) { try await service.deviceCall(browse(0), device: f.owner) }
        await #expect(throws: (any Error).self) { try await service.deviceCall(plan, device: f.peer) }
    }
}
