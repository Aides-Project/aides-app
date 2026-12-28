@testable import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct HomeRevocationTests {
    @Test(arguments: [false, true])
    func aCommittedRevocationCancelsGenerationButUnrelatedWritesDoNot(revoking: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let test = try await ReviewTestLibrary(root: root, store: store)
        let active = try await ContinuityConversation(fixture: f).submit("Prepare the opening notes", peer: true)
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx })
        var select = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .settings)
        select.settings = snapshot.settings
        select.settings?.modelID = model.id
        _ = try await f.service.homeAction(select, device: f.owner)
        var ask = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask)
        ask.conversationID = UUID()
        ask.question = "Explain which tasks are running and why."
        let status = try await HomeReplyPlan(ask, in: store.snapshot(), device: f.owner, now: .now)
        #expect(!status.supportsGeneration && status.tasks.map(\.taskID) == [active.run.id])
        ask.question = "Draft a status update for the running tasks."
        let plan = try await HomeReplyPlan(ask, in: store.snapshot(), device: f.owner, now: .now)
        try #require(plan.supportsGeneration && plan.tasks.map(\.taskID) == [active.run.id])
        let called = Mutex(0)
        let cancelled = Mutex(false)
        let client = ModelClient(exchange: { _ in
            Issue.record("Unexpected Home HTTP call")
            throw CancellationError()
        }, exchangeLines: { _, _ in
            Issue.record("Unexpected Home HTTP stream")
            throw CancellationError()
        }, localGenerate: { _, _, _ in
            called.withLock { $0 += 1 }
            // The write stream may coalesce progress. A final revocation
            // must still cancel the worker and prevent a late save.
            for _ in 0..<100 {
                try await store.update { state in state.revise() }
            }
            if revoking {
                try await store.update { state in
                    state.context.forgotten[active.origin] = true
                    state.revise()
                }
            }
            do {
                try await Task.sleep(for: revoking ? .seconds(3) : .milliseconds(60))
            } catch is CancellationError {
                cancelled.withLock { $0 = true }
                throw CancellationError()
            }
            return ModelOutput(text: "Generated reply", inputTokens: 240, outputTokens: 3)
        })
        let inference = HomeInference(library: test.library, client: client)
        let observers = await store.observerCount
        if revoking {
            await #expect(throws: (any Error).self) {
                try await plan.generate(using: inference, model: model, store: store)
            }
            #expect(cancelled.withLock { $0 })
            var state = await store.snapshot()
            #expect(throws: (any Error).self) { try plan.save("late result", in: &state, now: .now) }
            #expect(try await f.service.homeSnapshot(f.owner).conversations.isEmpty)
        } else {
            let text = try await plan.generate(using: inference, model: model, store: store)
            #expect(text.text == "Generated reply")
            #expect(!cancelled.withLock { $0 })
        }
        #expect(called.withLock { $0 } == 1)
        #expect(await store.observerCount == observers)
    }
}
