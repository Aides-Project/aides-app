@testable import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct HomeRevocationTests {
    enum Change: Sendable { case unrelated, deleteChat, forgetOnly }

    @Test(arguments: [Change.unrelated, .deleteChat, .forgetOnly])
    func aCommittedRevocationCancelsGenerationButUnrelatedWritesDoNot(_ change: Change) async throws {
        let revoking = change != .unrelated
        let approval = try await ActionFixture(cloud: false, storageOnly: true)
        let f = approval.base
        defer { f.cleanup() }
        try await approval.proposeChange()
        let store = f.service.store
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let test = try await ReviewTestLibrary(root: root, store: store)
        let active = approval.claim
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx })
        var select = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .settings)
        select.settings = snapshot.settings
        select.settings?.modelID = model.id
        _ = try await f.service.homeAction(select, device: f.owner)
        let item = try #require(snapshot.items.first)
        var ask = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask, item: item)
        ask.conversationID = UUID()
        ask.question = "Explain which tasks are running and why."
        let status = try await HomeReplyPlan(ask, in: store.snapshot(), device: f.owner, now: .now)
        #expect(status.supportsGeneration && status.items == [item.version])
        ask.question = "Draft a status update for the running tasks."
        let plan = try await HomeReplyPlan(ask, in: store.snapshot(), device: f.owner, now: .now)
        try #require(plan.supportsGeneration && plan.items == status.items)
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
                    if change == .forgetOnly {
                        state.context.forgotten[active.origin] = true
                    } else {
                        state.app.chats.removeAll { $0.id == active.run.chatID }
                    }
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
            if change == .forgetOnly {
                await #expect(throws: (any Error).self) {
                    try await store.commitHomeReply(plan, text: "late result", generated: nil, now: .now)
                }
                let reopened = try await AidesService(host: f.service.host)
                let persisted = await reopened.store.snapshot()
                #expect(persisted.context.forgotten[active.origin] == true)
                let chat = try #require(persisted.app.chats.first { $0.id == active.chatID })
                #expect(chat.messages.contains { $0.id == active.origin })
                let after = try await reopened.homeSnapshot(f.owner)
                #expect(after.conversations.isEmpty && !after.items.contains { $0.version == item.version })
                #expect(throws: (any Error).self) { try plan.check(persisted, now: .now) }
            }
        } else {
            let text = try await plan.generate(using: inference, model: model, store: store)
            #expect(text.text == "Generated reply")
            #expect(!cancelled.withLock { $0 })
        }
        #expect(called.withLock { $0 } == 1)
        #expect(await store.observerCount == observers)
    }
}


extension HomeRevocationTests {
    /// The real dispatch gate, in-flight observation, commit and snapshot,
    /// with a controlled local generator. Times exclude setup and seeding.
    @Test func measureAuthorizedReplyRoundTrip() async throws {
        guard ProcessInfo.processInfo.environment["AIDES_HOME_TIME_TREND"] == "1" else { return }
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let test = try await ReviewTestLibrary(root: root, store: store)
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let owner = f.owner
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx })
        var select = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .settings)
        select.settings = snapshot.settings
        select.settings?.modelID = model.id
        _ = try await f.service.homeAction(select, device: owner)
        let generator = ModelClient(exchange: { _ in throw CancellationError() },
                                  exchangeLines: { _, _ in throw CancellationError() },
                                  localGenerate: { _, _, _ in ModelOutput(text: "Noted", inputTokens: 64, outputTokens: 2) })
        let inference = HomeInference(library: test.library, client: generator)
        for depth in [0, 1, 3, 6] {
            var samples: [[Double]] = []
            for trial in 0...3 {
                let id = UUID()
                @Sendable func input(_ q: String) -> HomeAgentAction {
                    var ask = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask)
                    ask.conversationID = id
                    ask.question = q
                    ask.language = "en"
                    return ask
                }
                try await store.update { state in
                    for index in 0..<depth {
                        let text = "Section \(index) of the inventory. " + String(repeating: "paper ", count: 320)
                        let turn = try HomeReplyPlan(input(text), in: state, device: owner, now: .now)
                        let generated = HomeInference.Answer(output: ModelOutput(text: "Noted", inputTokens: 64, outputTokens: 2),
                                                             retained: index, omitted: 0)
                        try turn.save("Noted", in: &state, now: .now, generated: generated)
                    }
                }
                func clock() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
                var boundaries = [clock()]
                let current = await store.snapshot()
                boundaries.append(clock())
                let action = input(depth == 0 ? "What is an inventory?" : "Which section was the first?")
                let plan = try HomeReplyPlan(action, in: current, device: owner, now: .now)
                try #require(plan.modelHistoryIndices.count == depth && plan.supportsGeneration)
                boundaries.append(clock())
                let result = try await plan.generate(using: inference, model: model, store: store)
                boundaries.append(clock())
                let answer = plan.answer(interpretation: result.text)
                try await store.commitHomeReply(plan, text: answer, generated: result, now: .now)
                boundaries.append(clock())
                let visible = try await f.service.homeSnapshot(owner)
                boundaries.append(clock())
                #expect(visible.conversations.first(where: { $0.id == id })?.turns.last?.answer == "Noted")
                if trial > 0 {
                    let pairs = zip(boundaries.dropFirst(), boundaries)
                    let intervals = pairs.map { Double($0.0 - $0.1) / 1e6 }
                    samples.append(intervals + [intervals.reduce(0, +)])
                }
            }
            let stats = samples[0].indices.map { index in
                String(format: "%.4f", samples.map { $0[index] }.sorted()[1])
            }.joined(separator: ",")
            print("HomeRoundTrip turns=\(depth) warmup=1 n=3 medianMS=\(stats)")
        }
    }
}
