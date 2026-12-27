import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Real journal, recovery objects and a fresh production helper process per
/// write and history request. The local test pump replaces only the authenticated network hop.
struct ProjectEditRemoteHistoryTests {
    @Test(arguments: [ProjectEditMode.direct, .ask])
    func peerReviewsOwnerEditsAndAnotherClientRestoresExactBytes(_ mode: ProjectEditMode) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let third = try await f.service.pair(code: f.service.host.createInvite(), name: "Third").deviceID
        let session = try await RemoteProjectEditRunTests.Session(f, mode: mode)
        let store = f.service.store, run = session.claim.run.id, grant = session.grant
        let folder = f.root.appending(path: "remote").appending(path: f.folder.lastPathComponent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let other = f.folder.appending(path: "daily.md")
        let path = folder.appending(path: "daily.md")
        let before = Data("Day 1\r\nUnrelated change\n".utf8)
        let after = Data("Day 2\r\nUnrelated change\n".utf8)
        try before.write(to: path)
        try before.write(to: other)
        let target = try await RemoteProjectEditRelayRunTests.Device(f, session, folder: folder)
        let task = Task { try await target.listen() }
        do {
            let tool = RemoteProjectTool(gateway: session.gateway, store: store, claim: session.claim, model: f.model,
                                         grant: grant, intent: session.intent)
            let file = try await tool.read("daily.md", vacant: false, reference: "F1")
            let offer = ProjectToolOffer(nonce: "ED123456", files: [file])
            let proposal = #"{"offer":"ED123456","edits":[{"op":"modify","ref":"F1","old":"1","new":"2"}]}"#
            let commands = try offer.commands(from: proposal, run: run, intent: session.intent, grant: grant, limitedTo: nil)
            if mode == .ask {
                await #expect(throws: ApprovalWait.self) { try await tool.perform(commands) }
            } else {
                let result = try await tool.perform(commands)
                #expect(result?.items.first?.status == .verified)
            }
            func resolve(_ result: ProjectEditResults, device: UUID) async throws -> ProjectEditResults {
                if mode == .direct {
                    #expect(result.reviews.isEmpty)
                    return result
                }
                let review = try #require(result.reviews.first)
                let request = ProjectEditReviewRequest(revision: result.revision, id: review.id,
                    fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
                let first = try await store.routedEditResult(run, device: device, command: .decide(request)).summary
                let retry = try await store.routedEditResult(run, device: device, command: .decide(request)).summary
                #expect(first.revision == retry.revision)
                return first
            }
            let current = try await store.routedEditResult(run, device: third).summary
            if mode == .ask { #expect(try Data(contentsOf: path) == before) }
            let applied = try await resolve(current, device: f.peer)
            let row = try #require(applied.files.first)
            try #require(row.canUndo && row.status == .verified && applied.target == f.peer)
            #expect(try Data(contentsOf: path) == after)
            let page = try await store.routedEditResult(run, device: third, page: (applied.revision, row.id, 0))
            #expect(page.detail?.rows.contains(where: { $0.text == "Day 2" }) == true)
            let undo = ProjectEditReverseRequest(id: UUID(), revision: applied.revision, action: .undo, selected: [row.id])
            let requested = try await store.routedEditResult(run, device: third, command: .reverse(undo)).summary
            if mode == .ask { #expect(try Data(contentsOf: path) == after) }
            let reversed = try await resolve(requested, device: f.owner)
            try #require(reversed.files.first?.canRedo == true)
            #expect(try Data(contentsOf: path) == before)
            let replay = try await store.routedEditResult(run, device: third, command: .reverse(undo))
            #expect(replay.summary.revision == reversed.revision)
            let redo = ProjectEditReverseRequest(id: UUID(), revision: reversed.revision, action: .redo, selected: [row.id])
            let pending = try await store.routedEditResult(run, device: f.peer, command: .reverse(redo)).summary
            let redone = try await resolve(pending, device: third)
            #expect(redone.files.first?.canUndo == true && redone.revision > reversed.revision)
            #expect(try Data(contentsOf: path) == after)
            #expect(try Data(contentsOf: other) == before)
            try before.write(to: path, options: .atomic)
            let changed = try await store.routedEditResult(run, device: f.owner)
            #expect(changed.summary.files.first?.reason == "conflict")
            await #expect(throws: (any Error).self) { try await store.editResult(run, device: f.owner) }
        } catch {
            task.cancel()
            _ = try await task.value
            throw error
        }
        task.cancel()
        #expect(try await task.value == 3)
    }
}

extension ProjectEditRemoteHistoryTests {
    @Test func readingHistoryAndPreparingReversalsNeverAuthorizeDiskWrites() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let session = try await RemoteProjectEditRunTests.Session(f)
        let grant = session.grant, store = f.service.store
        let target = try await RemoteProjectEditRelayRunTests.Device(f, session, folder: f.folder)
        let peer = target.caller
        let state = await store.snapshot()
        let key = try #require(state.tokenOwners.first(where: { $0.value == f.owner })?.key)
        let caller = WorkspaceSession(workspace: grant.workspace, device: f.owner, credential: key)
        let item = UUID(), run = session.claim.run.id
        let seal = String(repeating: "d", count: 64)
        let reverse = ProjectEditReverseRequest(id: UUID(), revision: 1, action: .undo, selected: [item])
        let fake = ProjectEditReviewRequest(revision: 1, id: UUID(), fingerprint: seal, sequence: 1, selected: [item])
        let probes: [ProjectEditResultCommand?] = [nil, .reverse(reverse), .decide(fake)]
        for command in probes {
            let request = Task {
                try await WorkspaceSession.$current.withValue(caller) {
                    try await store.routedEditResult(run, device: caller.device, command: command)
                }
            }
            defer { request.cancel() }
            let inventory = RemoteEditCall.inventory(grant.workspace, [target.selection], [target.selection])
            guard case .job(let job) = try await f.service.remoteEditDevice(inventory, caller: peer) else {
                Issue.record("Expected a pending resource job")
                return
            }
            let raw = String(decoding: job.payload, as: UTF8.self)
            #expect(!raw.contains(key) && !raw.contains(peer.credential) && !raw.contains(f.folder.path))
            await #expect(throws: (any Error).self) {
                try await store.deviceEditCall(.permit(job.id, item, seal), caller: peer)
            }
            _ = try await store.deviceEditCall(.deliver(job.id, nil), caller: peer)
            await #expect(throws: (any Error).self) { try await request.value }
        }
    }
}
