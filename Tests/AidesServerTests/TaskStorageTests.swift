import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct TaskStorageTests {
    // Inspect the actual persisted header. A checkpoint write does not
    // rewrite the snapshot, and the decoded state uses the permission version.
    private func version(_ service: AidesService) async throws -> Int {
        struct Header: Decodable { let schemaVersion: Int }
        return try await service.store.inspect { _, tx in
            let data = try #require(try tx.rows("SELECT payload FROM state WHERE id=1").first)
            return try AppJSON.decoder().decode(Header.self, from: data).schemaVersion
        }
    }

    @Test(arguments: [false, true])
    func lookupIsProtectedBeforeProgressAndThroughAnInterruptedRetry(_ editing: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        if editing {
            try await service.store.update { state in
                state.editRevisions = [UUID(): UUID()]
                state.schemaVersion = ServerState.componentEditSchema
                state.revise()
            }
        }
        let ordinary = editing ? ServerState.componentEditSchema : ServerState.componentSchema
        #expect(try await version(service) == ordinary)
        let chat = ContinuityConversation(fixture: f)
        let claim = try await chat.submit("Compare the selected accounts.")
        let id = claim.run.id
        let protected = try await version(service)
        #expect(protected == (editing ? ServerState.taskEditSchema : ServerState.taskSchema))
        _ = try await service.store.recordProgress(claim, stepID: UUID(), expectedStep: 0, phase: .searching,
            checkpoint: .init(claim: claim, step: 1))
        #expect(try await version(service) == protected)
        try await service.store.update { state in
            try state.stopReply(claim, status: .waiting, reason: "interrupted")
        }
        let restarted = try await AidesService(host: service.host)
        let restored = await restarted.store.snapshot()
        #expect(restored.schemaVersion == ordinary)
        #expect((restored.editRevisions != nil) == editing)
        let saved = try await restarted.store.inspect { state, tx in
            try TaskLedger(tx).resumeCheckpoint(claim, in: state)
        }
        #expect(saved?.continuation?.goalSequence == 0)
        // Waiting created a Home entry. The task fence may disappear
        // after cancellation, but an existing Home ledger still needs its own.
        try #require(restored.homeAgent != nil)
        let both = editing ? ServerState.homeTaskEditSchema : ServerState.homeTaskSchema
        #expect(try await version(restarted) == both)
        _ = try await restarted.resumeTask(id, deviceID: f.peer)
        #expect(try await version(restarted) == both)
        _ = try await restarted.cancelTask(id, deviceID: f.owner)
        #expect(try await version(restarted) == (editing ? ServerState.homeEditSchema : ServerState.homeSchema))
        #expect(await restarted.store.snapshot().schemaVersion == ordinary)
        let remaining = try await restarted.store.inspect { _, tx in
            try tx.number("SELECT count(*) FROM sync_v1_checkpoint WHERE task=?", [.id(id)])
        }
        #expect(remaining == 0)
    }

    @Test func verifiedProjectReceiptsStillNeedProtectionAfterCancellation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let binding = try #require(await service.store.snapshot().chatState.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true, report: "result.md")
        let input = NewMessage(text: "Run check.sh and create result.md", modelID: f.model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, operation: intent)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        #expect(try await version(service) == ServerState.componentSchema)
        let claim = try #require(try await service.store.claimQueuedReply())
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: .init(workspace: service.host.directory), useLoop: true)
        try #require(await runtime.run() == .waiting)
        #expect(try await version(service) > ServerState.componentEditSchema)
        _ = try await service.cancelTask(claim.run.id, deviceID: f.peer)
        let restarted = try await AidesService(host: service.host)
        try await restarted.store.update { $0.revise() }
        let book = try await restarted.store.inspect { state, tx in
            try TaskLedger(tx).operations(claim.run, in: state)
        }
        #expect(book.entries.first?.status == .verified && book.entries.first?.goalSequence == 0)
        #expect(try await version(restarted) > ServerState.componentEditSchema)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "result.md").path))
    }
}
