import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct HomeReplyHistoryTests {
    @Test func onlyTheTailActuallyGeneratedAndRetainedByTheModelSurvivesRestart() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await ReviewTestLibrary(root: root, store: store)
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        var select = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .settings)
        select.settings = snapshot.settings
        select.settings?.modelID = model.id
        _ = try await f.service.homeAction(select, device: f.owner)
        let thread = UUID()
        let device = f.owner
        let workspace = snapshot.workspaceID
        @Sendable func plan(_ question: String, _ state: ServerState) throws -> HomeReplyPlan {
            var action = HomeAgentAction(workspaceID: workspace, action: .ask)
            action.conversationID = thread
            action.question = question
            action.language = "en"
            return try HomeReplyPlan(action, in: state, device: device, now: .now)
        }
        // Seed genuine host turns with a controlled local generation result.
        // The host must persist no unbounded copies of prompts or responses.
        for index in 0..<8 {
            try await store.update { state in
                let request = try plan("Section \(index) of the inventory. " + String(repeating: "abc ", count: 930), state)
                #expect(request.modelHistory.count == index)
                let answer = "Noted section \(index)."
                let reply = HomeInference.Answer(output: ModelOutput(text: answer, inputTokens: 128, outputTokens: 6),
                                                 retained: index, omitted: 0)
                try request.save(answer, in: &state, now: .now, generated: reply)
            }
        }
        let loaded = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let all = try plan("Which section was the first?", loaded)
        #expect(all.modelHistoryIndices == Array(0..<8))
        #expect(all.modelHistory.first?.answer == "Noted section 0.")
        var resized = loaded
        let modelIndex = try #require(resized.app.models.firstIndex { $0.id == model.id })
        resized.app.models[modelIndex].contextLength = 512
        #expect(throws: (any Error).self) { try all.check(resized, now: .now) }
        var switched = loaded
        let other = try #require(switched.app.models.first { $0.id != model.id && $0.kind == .mlx && $0.canRun })
        switched.homeAgent?.settings.modelID = other.id
        #expect(try plan("New request", switched).modelHistory.isEmpty)
        let changeTopic = try plan("New topic: What is 17 plus 25?", loaded)
        #expect(changeTopic.supportsGeneration && changeTopic.modelHistoryIndices == all.modelHistoryIndices)
        let current = try plan("What is 17 plus 25?", loaded)
        let reduced = HomeInference.Answer(output: ModelOutput(text: "42", inputTokens: 700, outputTokens: 2),
                                           retained: 1, omitted: 7)
        try await store.commitHomeReply(current, text: "42", generated: reduced, now: .now)
        let after = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let next = try plan("Add ten to your previous answer.", after)
        #expect(next.modelHistory.map(\.answer) == ["Noted section 7.", "42"])
        #expect(next.conversation.turns.count == 9 && next.conversation.turns.last?.omittedHistory == true)
        let earliest = try plan("What was my first question?", after)
        #expect(earliest.supportsGeneration && earliest.modelHistoryIndices == next.modelHistoryIndices)
        let calls = Mutex<[ModelRequest]>([])
        let client = ModelClient(exchange: { _ in throw CancellationError() },
            exchangeLines: { _, _ in throw CancellationError() }, localGenerate: { request, _, _ in
                calls.withLock { $0.append(request) }
                throw ModelExecutionError.outputLimit
            })
        let outcome = try await next.resolve(using: HomeInference(library: library.library, client: client), store: store)
        #expect(calls.withLock { $0.count } == 1)
        #expect(calls.withLock { $0.first?.context.history.map(\.text) } == next.modelHistory.flatMap { [$0.question, $0.answer] })
        #expect(outcome.generated == nil && outcome.text.contains("output limit"))
        #expect(!outcome.text.contains("unavailable") && outcome.text != next.answer(interpretation: nil, capacity: .input))
        try await store.commitHomeReply(next, text: outcome.text, generated: outcome.generated, now: .now)
        let restored = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let missing = try plan("Repeat your previous answer.", restored)
        #expect(missing.supportsGeneration && missing.modelHistory.isEmpty)
        let independent = try plan("New question: What is eight times seven?", restored)
        #expect(independent.modelHistory.isEmpty && independent.supportsGeneration)
        #expect(restored.runs.isEmpty && restored.context.calls.isEmpty)
    }

    @Test func legacyProofCannotBridgeMissingTurnsOrClaimANewLongTail() throws {
        let model = ModelProfile(name: "Local", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        var history = HomeAgentConversation()
        history.turns = (0..<8).map { .init(question: "Q\($0)", answer: "A\($0)") }
        var record = HomeAgentLedger.Conversation(owner: UUID(), value: history)
        record.generalTail = 6
        let old = try AppJSON.decoder().decode(HomeAgentLedger.Conversation.self, from: AppJSON.encoder().encode(record))
        #expect(HomeReplyHistory.indices(old, model: model) == Array(2..<8))
        record.generalTail = 7
        #expect(HomeReplyHistory.indices(record, model: model).isEmpty)
        record.generalTail = 2
        record.generalIndices = [1, 3, 6, 7]
        #expect(HomeReplyHistory.indices(record, model: model) == [6, 7])
        record.generalIndices = [1, 3, 5, 7]
        #expect(HomeReplyHistory.indices(record, model: model).isEmpty)
        record.generalIndices = nil
        record.generatedTail = .init(modelID: model.id, model: model.model, count: 8, end: 8)
        #expect(HomeReplyHistory.indices(record, model: model).isEmpty) // mixed proofs
        record.generalTail = nil
        record.value.turns[3].itemVersions = ["bound"]
        #expect(HomeReplyHistory.indices(record, model: model) == Array(4..<8))
        record.value.turns[5].updatedTaskIDs = [UUID()]
        #expect(HomeReplyHistory.indices(record, model: model) == [6, 7])
        record.value.turns[6].scopeQuery = .start(status: .queued, revision: 1)
        #expect(HomeReplyHistory.indices(record, model: model) == [7])
        record.value.turns.append(.init(question: "new", answer: "not generated"))
        #expect(HomeReplyHistory.indices(record, model: model).isEmpty)
    }
}
