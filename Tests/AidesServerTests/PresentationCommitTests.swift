import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct PresentationCommitTests {
    private struct Fixture {
        let model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "local", downloadAvailable: true)
        let store: StateStore<ServerState>
        let claim: ClaimedReply
        let plan: ContextPlan
        let answer: CallResult

        init(_ root: URL) throws {
            let device = PairedDevice(name: "Fixture")
            let origin = Message("Create an interactive canvas with a slider.", role: .user)
            var chat = Chat(title: "Fixture", role: .task)
            chat.messages.append(origin)
            var state = ServerState()
            state.workspaceID = UUID()
            state.contextRevision = 0
            state.app.devices = [device]
            state.app.models = [model]
            state.app.chats = [chat]
            let run = Run(chatID: chat.id, input: origin, modelID: model.id, authority: .frozen(cutoff: 0))
            state.runs = [run]
            var request = ContextRequest(scope: try state.resolve(chat), deviceID: device.id, taskID: run.id,
                origin: origin.id, modelID: model.id, connectionID: nil, credentialRevision: nil,
                preferenceRevision: 0, cutoff: 0)
            try request.freeze(work: run, model: model, in: state)
            state.context.requests[run.id] = request
            claim = try #require(try state.claimReply())
            let input = ModelContext(applicationInstructions: "Respond.", currentMessage: .init(role: .user, text: origin.text))
            var fitted = ContextPlan(purpose: .reply, input: input, trace: .init())
            fitted.selectPresentation(for: model)
            plan = fitted
            let header = try #require(fitted.presentationOffer?.header)
            let body = #"""
            {"summary":"Drag the slider to double the number.","blocks":[
              {"kind":"markdown","text":"Double a number"},
              {"kind":"canvas","fallback":"Number slider","payload":{"version":1,
                "title":"Double","purpose":"Example","summary":"Double a number","interaction":"Move n",
                "controls":[{"kind":"slider","id":"n","label":"Number","min":0,"max":10,"step":1}],
                "initialState":{"n":2,"result":4},"script":"if(event)state.n=event.value;state.result=2*state.n;return {state};"}}
            ]}
            """#
            answer = .init(id: UUID(), output: .init(text: header + "\n" + body, inputTokens: 8, outputTokens: 13))
            try state.reserveCall(answer.id, for: claim, purpose: .reply, modelID: model.id)
            state.context.calls[answer.id]?.dispatchedAt = .now
            store = try StateStore(directory: root, defaultState: state)
        }

        func commit(_ prepared: PreparedReply) async throws {
            try await store.update { state in
                try state.completeReply(claim, model: model, result: answer, trace: plan.trace, prepared: prepared)
            }
        }
    }

    @Test func artifactIndexFailureRollsBackUsageJournalAndMessageTogether() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try Fixture(root)
        let before = await f.store.snapshot()
        let prepared = before.prepareReply(claim: f.claim, result: f.answer, plan: f.plan, workspace: root)
        defer { withExtendedLifetime(prepared) {} }
        let cursor = try await f.store.inspect { _, tx in try TaskLedger(tx).head().cursor }
        try await f.store.auxiliary { _, tx in
            try tx.write("""
                CREATE TRIGGER fault BEFORE INSERT ON context_v1
                WHEN NEW.key LIKE 'artifact:%' BEGIN SELECT RAISE(ABORT, 'simulate interrupted commit'); END
                """)
        }
        await #expect(throws: StorageError.self) { try await f.commit(prepared) }
        let unchanged = try #require(try StateStore<ServerState>.readExisting(directory: root))
        #expect(unchanged.artifacts.isEmpty && unchanged.runs[0].status == .running)
        #expect(unchanged.app.metrics.requests == 0 && unchanged.app.chats[0].messages.count == 1)
        #expect(unchanged.context.calls[f.answer.id]?.receivedAt == nil && unchanged.context.traces.isEmpty)
        let afterFailure = try await f.store.inspect { _, tx in try TaskLedger(tx).head().cursor }
        #expect(cursor == afterFailure)
        try await f.store.auxiliary { _, tx in
            try tx.write("DROP TRIGGER fault")
            try tx.write("""
                CREATE TRIGGER journal_fault BEFORE INSERT ON sync_v1_log
                BEGIN SELECT RAISE(ABORT, 'interrupt after artifact insert'); END
                """)
        }
        await #expect(throws: StorageError.self) { try await f.commit(prepared) }
        let rolledBack = try #require(try StateStore<ServerState>.readExisting(directory: root))
        #expect(rolledBack.artifacts.isEmpty && rolledBack.app.chats[0].messages.count == 1)
        #expect(rolledBack.context.calls[f.answer.id]?.receivedAt == nil && rolledBack.app.metrics.requests == 0)
        let afterJournalFailure = try await f.store.inspect { _, tx in try TaskLedger(tx).head().cursor }
        #expect(afterJournalFailure == cursor)
        try await f.store.auxiliary { _, tx in try tx.write("DROP TRIGGER journal_fault") }
        try await f.commit(prepared)
        await #expect(throws: ObsoleteAttempt.self) { try await f.commit(prepared) }
        let saved = try #require(try StateStore<ServerState>.readExisting(directory: root))
        let messages = saved.app.chats[0].messages
        #expect(messages.map(\.id) == [f.claim.origin, f.claim.run.id])
        #expect(messages.last?.text == "Drag the slider to double the number.")
        let blocks = try #require(messages.last?.presentation?.blocks)
        #expect(blocks.map(\.kind) == ["markdown", "canvas"])
        #expect(saved.artifacts.count == 1 && saved.app.metrics.requests == 1)
        #expect(saved.context.traces[f.claim.run.id]?.inputTokens == 8 && saved.app.metrics.outputTokens == 13)
        let record = try #require(saved.artifacts.values.first)
        #expect(record.messageID == f.claim.run.id && record.chatID == f.claim.chatID && record.ref == blocks.last?.artifact)
        let object = try ArtifactFiles(directory: root).read(record)
        #expect(try CanvasDocument.decode(object, validators: .standard).snapshot.basis == .example)
        let durable = try [saved.workspaceSnapshot()] + Array(saved.workspaceRows().values)
        for bytes in durable {
            let text = String(decoding: bytes, as: UTF8.self)
            #expect(!text.contains("state.result") && !text.contains("AIDES-PRESENTATION/"))
        }
        let afterCommit = try await f.store.inspect { _, tx in try TaskLedger(tx).head().cursor }
        #expect(afterCommit.position == cursor.position + 1)
    }

    @Test func fileLostAfterPreparationCommitsOnlyTheSafeSummary() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try Fixture(root)
        let before = await f.store.snapshot()
        let prepared = before.prepareReply(claim: f.claim, result: f.answer, plan: f.plan, workspace: root)
        let workspace = try #require(before.workspaceID)
        let folder = root.appending(path: ArtifactFiles.folderName).appending(path: workspace.uuidString)
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let blob = try #require(entries.first(where: { $0.pathExtension == "blob" }))
        try FileManager.default.removeItem(at: blob)
        try await f.commit(prepared)
        let result = try #require(try StateStore<ServerState>.readExisting(directory: root))
        #expect(result.artifacts.isEmpty && result.runs[0].status == .completed)
        #expect(result.app.chats[0].messages.count == 2 && result.app.chats[0].messages.last?.presentation == nil)
        #expect(result.app.chats[0].messages.last?.text == "Drag the slider to double the number.")
        #expect(result.app.metrics.requests == 1)
    }

    @Test func cancelledOrSubstitutedResultsCannotAdoptPreparedFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try Fixture(root)
        var state = await f.store.snapshot()
        let prepared = state.prepareReply(claim: f.claim, result: f.answer, plan: f.plan, workspace: root)
        let other = CallResult(id: f.answer.id, output: .init(text: "Substitute", inputTokens: 8, outputTokens: 13))
        #expect(throws: ObsoleteAttempt.self) {
            try state.completeReply(f.claim, model: f.model, result: other, trace: f.plan.trace, prepared: prepared)
        }
        _ = try await f.store.update { state in try state.cancelReply(f.claim.run.id) }
        await #expect(throws: ObsoleteAttempt.self) { try await f.commit(prepared) }
        try await f.store.update { state in
            if state.receive(f.answer, for: f.claim.owner) { state.revise() }
        }
        let saved = try #require(try StateStore<ServerState>.readExisting(directory: root))
        #expect(saved.artifacts.isEmpty && saved.app.chats[0].messages.count == 1)
        #expect(saved.runs[0].status == .cancelled && saved.app.metrics.requests == 1)
    }
}
