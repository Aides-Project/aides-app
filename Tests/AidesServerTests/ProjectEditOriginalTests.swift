import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ProjectEditOriginalTests {
    @Test func downloadIsBoundToExactRequestAndExpires() throws {
        let request = ProjectEditOriginalRequest(revision: 4, file: UUID(), binding: UUID(), target: UUID())
        let bytes = Data("old\r\ntext".utf8)
        let run = UUID()
        let original = ProjectEditOriginal(request: request, run: run, expires: .now.addingTimeInterval(60),
                                           digest: LocalImport.digest(bytes), bytes: bytes)
        #expect(original.matches(request, run: run))
        #expect(!original.matches(request, run: UUID()))
        #expect(!original.matches(request, run: run, now: original.expires))
        let body = try AppJSON.encoder().encode(request)
        let extra = Data(("{\"path\":\"private\"," + String(decoding: body, as: UTF8.self).dropFirst()).utf8)
        #expect(throws: (any Error).self) { try AppJSON.decoder().decode(ProjectEditOriginalRequest.self, from: extra) }
    }
}

extension ProjectEditOriginalTests {
    /// Stop after a real swap but before the final receipt. Replacing the
    /// destination forces reconciliation to quarantine rather than retry.
    @Test func freshThirdDeviceCanSaveOnlyTheExactOriginalUntilRevocation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let peer = try await f.service.pair(code: f.service.host.createInvite(), name: "Third")
        let path = f.folder.appending(path: "daily.txt")
        let original = Data("\u{feff}original\r\nno newline".utf8)
        let manual = Data("third party".utf8)
        try original.write(to: path)
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.modify, ["daily.txt"]), mode: .ask)
        let commands = try [tool.edit("daily.txt", "changed")]
        await #expect(throws: ApprovalWait.self) { try await tool.execute(commands) }
        let grant = tool.grant
        var batch = try await tool.batch()
        let item = try #require(batch.plan.items.first)
        let run = tool.claim.run.id
        let workspace = f.service.host.directory
        let saved = try interruptSwap(batch: &batch, workspace: workspace, itemID: item.id)
        try manual.write(to: path, options: .atomic)
        let store = f.service.store
        let result = try await store.editResult(run, device: peer.deviceID).summary
        try #require(result.files.first?.status == .unknown)
        let request = ProjectEditOriginalRequest(revision: result.revision, file: item.id,
                                                 binding: result.binding, target: result.target)
        let stale = ProjectEditOriginalRequest(revision: result.revision + 1, file: item.id,
                                               binding: result.binding, target: result.target)
        let state = await store.snapshot()
        let scope = try ProjectEditResultScope(run: run, device: f.owner, state: state, gateway: tool.gateway)
        let current = try await tool.batch()
        #expect(throws: (any Error).self) {
            try scope.history.original(request, batches: [current], grant: grant, workspace: workspace, now: current.expires)
        }
        let expired = try scope.history.results([current], grant: grant, verified: [], now: current.expires) { _ in false }
        #expect(expired.summary.files.first?.status == .unknown && expired.details.isEmpty)
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: f.service)
            func send(_ input: ProjectEditOriginalRequest) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: peer.token)
                headers.add(name: ProjectEditProtocol.header, value: ProjectEditProtocol.version)
                let url = "/api/v1/tasks/\(run)/edit-results/original"
                let data = try AppJSON.encoder().encode(input)
                let message = Request(application: app, method: .POST, url: .init(string: url),
                                      headers: headers, collectedBody: ByteBuffer(bytes: data),
                                      on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: message).get()
            }
            #expect(try await send(stale).status == .conflict)
            let response = try await send(request)
            try #require(response.status == .ok)
            #expect(response.headers.first(name: .cacheControl) == "no-store")
            let data = try #require(response.body.data)
            let reply = try AppJSON.decoder().decode(ProjectEditOriginal.self, from: data)
            #expect(reply.matches(request, run: run) && reply.bytes == original)
            #expect(!String(decoding: data, as: UTF8.self).contains(".aides-"))
            let local = try await store.editOriginal(run, device: f.owner, request: request)
            #expect(local.bytes == original)
            #expect(try await tool.batch() == current)
            // An identical replacement at the recovery location is still
            // foreign. No candidate from the plan may be offered instead.
            try original.write(to: saved, options: .atomic)
            #expect(try await send(request).status == .conflict)
            _ = try await f.service.setProjectEditFolder(grant.project, change: .init(
                area: grant.area, target: grant.grantor, previous: grant.binding.revision,
                ticket: nil, access: nil, remove: true), device: f.peer)
            #expect(try await send(request).status == .forbidden)
            _ = try await f.service.revoke(peer.deviceID, deviceID: f.owner)
            #expect(try await send(request).status == .unauthorized)
            #expect(try Data(contentsOf: path) == manual)
            #expect(try Data(contentsOf: saved) == original)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
    private func interruptSwap(batch: inout ProjectEditBatch, workspace: URL, itemID: UUID) throws -> URL {
        let grant = batch.grant
        let slot = try ProjectEditJournal.access(directory: workspace, workspace: grant.workspace, create: false) { journal in
            try batch.authorize(.init(id: batch.plan.id, fingerprint: batch.plan.fingerprint,
                                      sequence: 1, selected: [itemID]), device: grant.grantor)
            try journal.saveBatch(&batch)
            let witness = try ProjectEditWitness(batch: batch, index: 0, workspace: workspace)
            let dispatch = try witness.prepare(operation: batch.plan.id, order: journal.nextEditOrder())
            batch.setStatus(0, .dispatched, receipt: dispatch)
            try journal.saveBatch(&batch)
            try dispatch.storage.withParent(recovery: true) { storage in
                try witness.source.withParent(grant: grant) { parent, name in
                    try ProjectEditExchange.commit(from: storage, old: witness.slot, to: parent, new: name, swap: true)
                }
            }
            return dispatch.storage.root.appending(path: witness.slot)
        }
        return try #require(slot)
    }

    @Test func isolatedResourceProcessReadsOnlyTheMatchingSelectionWithoutPermits() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let file = f.folder.appending(path: "daily.txt")
        let before = Data("original".utf8)
        let manual = Data("newer manual edit".utf8)
        try before.write(to: file)
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.modify, ["daily.txt"]), mode: .ask)
        let state = await f.service.store.snapshot()
        let intent = try #require(state.context.requests[tool.claim.run.id]?.editIntent)
        let grant = tool.grant
        let selection = UUID()
        let directory = f.root.appending(path: grant.workspace.uuidString).appending(path: grant.grantor.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        func query<T: Decodable>(_ command: RemoteDiskCommand, using chosen: UUID) async throws -> T {
            let job = RemoteEditJob(id: UUID(), workspace: grant.workspace, area: grant.area,
                                    project: grant.project, requester: intent.device, selection: chosen,
                                    binding: grant.binding, payload: try AppJSON.encoder().encode(command))
            let request = RemoteEditDiskRequest(job: job, directory: directory, workspace: grant.workspace,
                                                area: grant.area, project: grant.project, target: grant.grantor,
                                                selection: chosen, root: grant.root, access: grant.binding.access)
            let response = try await RemoteEditDiskProcess.exchange(request) { _, _, _ in
                Issue.record("Original recovery requested a write permit")
                return .idle
            }
            #expect(!String(decoding: response, as: UTF8.self).contains(".aides-edit-recovery"))
            return try AppJSON.decoder().decode(T.self, from: response)
        }
        let baseline: RemoteDiskFile = try await query(.read(intent, "daily.txt", false), using: selection)
        let edit = RemoteDiskEdit(input: .init(kind: .modify, name: "daily.txt", text: "changed"),
                                  source: baseline.seal, destination: nil)
        let prepared: RemoteDiskPlan = try await query(.prepare(intent, [edit]), using: selection)
        let id = try #require(prepared.plan?.items.first?.id)
        let batch = try ProjectEditJournal.access(directory: directory, workspace: grant.workspace, create: false) {
            try #require(try $0.batches().first)
        }
        var pending = try #require(batch)
        let slot = try interruptSwap(batch: &pending, workspace: directory, itemID: id)
        try manual.write(to: file, options: .atomic)
        let scope = ProjectEditHistoryScope(run: intent.task, chat: intent.chat, origin: intent.origin,
                                            editable: true, setting: intent.setting, waiting: false)
        func history(_ action: RemoteDiskHistory.Action) -> RemoteDiskCommand {
            .history(.init(scope: scope, members: [RemoteDiskHistory.member(intent.device, run: intent.task)],
                           action: action))
        }
        let receipt: RemoteHistoryReply = try await query(history(.summary), using: selection)
        try #require(receipt.summary.files.first?.status == .unknown)
        let request = ProjectEditOriginalRequest(revision: receipt.summary.revision, file: id,
                                                 binding: grant.binding.revision, target: grant.grantor)
        let original: ProjectEditOriginal = try await query(history(.original(request)), using: selection)
        #expect(original.matches(request, run: intent.task) && original.bytes == before)
        await #expect(throws: (any Error).self) {
            let _: ProjectEditOriginal = try await query(history(.original(request)), using: UUID())
        }
        #expect(try Data(contentsOf: file) == manual && Data(contentsOf: slot) == before)
    }
}
