import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditAdversarialCancellationTests {
    @Test func cancelledSecondDispatchPreservesFirstAndRejectsNewRunWithStaleBaseline() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let directory = f.service.host.directory
        let file = f.folder.appending(path: "first.md")
        let before = "Reading week one"
        let after = "Reading week two"
        try Data(before.utf8).write(to: file)
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .init(changes: [.init(kind: .modify, name: "first.md"), .init(kind: .create, name: "next.md"), .init(kind: .create, name: "last.md")]))
        let commands = try [tool.edit("first.md", after), tool.edit("next.md", "2", new: true),
                            tool.edit("last.md", "3", new: true)]
        let stale = try tool.edit("first.md", "Reading week three")
        let state = await f.service.store.snapshot()
        let scope = try tool.gateway.toolScope(tool.claim, f.model, state)
        let operation = try ProjectToolEdit.operation(run: tool.claim.run.id)
        let prepared = try scope.prepare(commands, operation: operation, history: [])
        try #require(prepared.rule == .routine)
        let result = try await Task {
            try ProjectEditJournal.access(directory: directory, workspace: tool.grant.workspace, create: true) { journal in
                var batch = prepared.batch
                try journal.saveBatch(&batch)
                try tool.gateway.executeBatch(&batch, decision: nil, device: f.peer, state: state, journal: journal) {
                    if try journal.batches().first?.plan.items[1].status == .dispatched {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    _ = try tool.gateway.toolScope(tool.claim, f.model, state)
                }
                return batch
            }
        }.value
        let batch = try #require(result)
        #expect(batch.plan.items.map(\.status) == [.verified, .failed, .skipped])
        #expect(batch.plan.items[1].reason == "cancelled")
        let first = try #require(batch.plan.items.first)
        let saved = try #require(batch.receipts[first.id]?.recovery)
        #expect(try saved.chunk(0..<saved.size, recovery: true) == Data(before.utf8))
        let current = try ComponentFilePin.choose(file, directory: false)
        #expect(current.version == batch.receipts[first.id]?.pin?.version)
        #expect(try await tool.execute(commands) == batch.plan)
        _ = try await f.service.store.update { try $0.cancelReply(tool.claim.run.id) }
        await #expect(throws: (any Error).self) { try await tool.execute(commands) }
        let previous = try await f.service.store.editResult(tool.claim.run.id, device: f.owner).summary
        #expect(previous.files.filter(\.canUndo).map(\.id) == [first.id])

        let input = NewMessage(text: "修改 first.md", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, requestID: UUID())
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        }
        try await f.restoreSealedEdit(.files(.modify, ["first.md"]))
        let next = try #require(try await f.service.store.claimQueuedReply())
        try #require(next.run.editSeal != nil && next.run.id != tool.claim.run.id)
        let secondID = try ProjectToolEdit.operation(run: next.run.id)
        await #expect(throws: (any Error).self) {
            try await tool.gateway.runProjectEdits(claim: next, model: f.model, store: f.service.store,
                                                   operation: secondID, commands: [stale])
        }
        #expect(try Data(contentsOf: file) == Data(after.utf8))
        #expect(try ComponentFilePin.choose(file, directory: false) == current)
        for name in ["next.md", "last.md"] {
            #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: name).path))
        }

        let undo = ProjectEditReverseRequest(id: UUID(), revision: previous.revision, action: .undo, selected: [first.id])
        let restored = try await f.service.store.editResult(tool.claim.run.id, device: f.owner,
                                                            command: .reverse(undo)).summary
        #expect(restored.files.filter(\.canRedo).map(\.id) == [first.id])
        #expect(try Data(contentsOf: file) == Data(before.utf8))
    }
}
