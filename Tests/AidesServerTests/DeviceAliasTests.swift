import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct DeviceAliasTests {
    private func edit(_ current: DeviceAlias, _ name: String, in workspace: UUID) -> DeviceCall {
        var request = DeviceCall(.setAlias, workspace: workspace)
        request.target = current.id
        request.aliasRevision = current.revision
        request.name = name
        return request
    }

    @Test(arguments: [false, true])
    func pairedAliasesDoNotGrantAccessOrMoveTasks(reverse: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let target = reverse ? f.peer : f.owner
        let editor = reverse ? f.owner : f.peer
        let third = try await service.pair(code: service.host.createInvite(), name: "Peer").deviceID
        let initial = await service.store.snapshot()
        let id = try #require(initial.workspaceID)
        let poll = DeviceCall(.poll, workspace: id)
        let start = try await service.deviceCall(poll, device: editor).board
        let before = try #require(start.aliases?.first { $0.id == target })
        let request = edit(before, "书房", in: id)
        let named = try await service.deviceCall(request, device: editor).board
        #expect(named.profiles.isEmpty && named.host == nil)
        let first = try #require(named.aliases?.first { $0.id == target })
        #expect(first.value == "书房" && first.editor == editor && first.revision != before.revision)

        var heartbeat = DeviceCall(.register, workspace: id)
        let grant = FolderGrant(workspace: id, device: target, area: f.chat.areaID, project: f.chat.projectID,
                                label: "Folder", listing: [])
        heartbeat.profile = .init(target, alias: "Old", enabled: true, grant: grant)
        let profile = try #require(try await service.deviceCall(heartbeat, device: target).board.profiles.first)
        #expect(profile.alias == "书房" && profile.verifiedHost != true)
        await #expect(throws: Abort.self) { try await service.deviceCall(heartbeat, device: editor) }
        let input = NewMessage(text: "列出文件 书房", modelID: f.model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil, targetDevice: target)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: editor)
        let snapshot = await service.store.snapshot()
        let run = try #require(snapshot.runs.last?.id)
        let pin = try #require(snapshot.context.requests[run])
        #expect(pin.deviceTurn?.target == target)
        var plan = DeviceCall(.plan, workspace: id)
        plan.target = target
        plan.operation = .list
        plan.run = run
        plan.grant = grant.version
        let ticket = try #require(try await service.deviceCall(plan, device: editor).board.tickets.last)
        try await service.store.update { $0.devices?.profiles[0].lastSeen = .distantPast }
        let changed = try await service.deviceCall(edit(first, "Desk", in: id), device: third).board
        let offline = try #require(changed.profiles.first)
        #expect(!offline.online && offline.alias == "Desk" && offline.grant == grant)
        #expect(offline.access?.fileVersion == profile.access?.fileVersion && offline.verifiedHost != true)
        let replay = try await service.deviceCall(heartbeat, device: target).board
        #expect(replay.profiles.first?.alias == "Desk" && replay.tickets.last == ticket)
        let peer = try #require(replay.aliases?.first { $0.id == editor })
        _ = try await service.deviceCall(edit(peer, "desk", in: id), device: target)
        let latest = await service.store.snapshot()
        #expect(latest.app.devices.map(\.name) == initial.app.devices.map(\.name))
        #expect(latest.context.requests[run]?.deviceTurn == pin.deviceTurn)
        let policy = Policy()
        let ambiguity = try policy.resolveTurn(pin, text: "List files on Desk", selected: nil, cloud: false, in: latest)
        #expect(!ambiguity.clarify && ambiguity.target == nil && ambiguity.action == nil)
        let selected = try policy.resolveTurn(pin, text: "List files on Desk", selected: editor, cloud: false, in: latest)
        #expect(!selected.clarify && selected.target == editor)
        let reopened = try await AidesService(host: service.host)
        let restored = try await reopened.deviceCall(poll, device: third).board
        #expect(restored.aliases == latest.devices?.aliases)
        // The workspace persists ISO 8601 seconds, while the in-memory deadline
        // includes subsecond precision. Compare every field at storage precision.
        let persisted = try AppJSON.decoder().decode(FileTicket.self, from: AppJSON.encoder().encode(ticket))
        let recovered = try #require(restored.tickets.last)
        #expect(recovered == persisted)
        #expect(try TaskBasis.fingerprint(recovered.basis) == ticket.fingerprint)
    }

    @Test func legacyMigrationCompetingEditsAndRevocation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let a = f.owner, b = f.peer
        let c = try await service.pair(code: service.host.createInvite(), name: "Peer").deviceID
        let id = try #require(await service.store.snapshot().workspaceID)
        let poll = DeviceCall(.poll, workspace: id)
        try await service.store.update { state in
            var board = DeviceBoard()
            board.profiles = [.init(a, alias: "Legacy", enabled: false)]
            state.devices = board
        }
        let migrated = try await service.deviceCall(poll, device: c).board
        let old = try #require(migrated.aliases?.first { $0.id == a })
        #expect(old.value == "Legacy")
        let edits = [(a, edit(old, "A", in: id)), (b, edit(old, "B", in: id)), (c, edit(old, "C", in: id))]
        let results = await withTaskGroup(of: Int.self) { group in
            for (sender, change) in edits {
                group.addTask {
                    do { _ = try await service.deviceCall(change, device: sender); return 200 }
                    catch let failure as Abort { return Int(failure.status.code) }
                    catch { return 0 }
                }
            }
            var codes = [Int]()
            for await value in group { codes.append(value) }
            return codes.sorted()
        }
        #expect(results == [200, 409, 409])
        let read = try await service.deviceCall(poll, device: b).board
        let winner = try #require(read.aliases?.first { $0.id == a })
        #expect(winner.revision != old.revision)
        #expect(read.accessSequence == (migrated.accessSequence ?? 0) + 1)
        for value in ["/tmp", "a\u{202E}b", String(repeating: "字", count: 27)] {
            let invalid = edit(winner, value, in: id)
            await #expect(throws: Abort.self) { try await service.deviceCall(invalid, device: b) }
        }
        let wrong = edit(winner, "", in: UUID())
        await #expect(throws: Abort.self) { try await service.deviceCall(wrong, device: c) }
        var forged = edit(winner, "", in: id)
        forged.profile = .init(a, alias: "", enabled: true)
        await #expect(throws: Abort.self) { try await service.deviceCall(forged, device: b) }
        _ = try await service.revoke(c, deviceID: b)
        let clear = edit(winner, "", in: id)
        await #expect(throws: Abort.self) { try await service.deviceCall(clear, device: c) }
        let cleared = try await service.deviceCall(clear, device: b).board
        #expect(cleared.profiles.first?.alias == "")
        _ = try await service.revoke(a, deviceID: b)
        let removed = try #require(cleared.aliases?.first { $0.id == a })
        let stale = edit(removed, "Deleted", in: id)
        await #expect(throws: Abort.self) { try await service.deviceCall(stale, device: b) }
        let after = try await service.deviceCall(poll, device: b).board
        #expect(after.aliases?.map(\.id) == [b])
    }
}
