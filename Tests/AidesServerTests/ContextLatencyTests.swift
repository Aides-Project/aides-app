@testable import AidesCore
import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Optional CPU attribution for the isolated, synthetic --case long benchmark.
/// Replay policy checks on a single snapshot. No model, file or remote provider.
struct ContextLatencyTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_CONTEXT_LATENCY"] == "1"))
    func breakdown() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let registry = ContinuityConversation(fixture: f).registry
        var state = await store.snapshot()
        for i in 0...240 {
            let text = String(repeating: String(UnicodeScalar(0x5210 + i)!), count: 850 + (37 * i) % 61) + "。"
            let input = NewMessage(text: text, modelID: f.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil)
            let user = Message(text, role: .user)
            let scope = try state.resolve(f.chat)
            state.app.chats[0].messages.append(user)
            try state.enqueueMessage(user, input: input, replyID: UUID(), deviceID: i % 2 == 0 ? f.owner : f.peer,
                                     scope: scope, model: f.model, hostInfo: f.service.host.deviceDescription)
            state.revise()
            let claim = try #require(try state.claimReply())
            if i == 16 || i == 240 {
                let snapshot = state
                for _ in 0..<3 {
                    try await HistoryClassification.$current.withValue(HistoryClassification()) {
                        try await measure(snapshot, f.model, claim, registry)
                    }
                }
            }
            var trace = ContextTrace()
            trace.calls = 1
            let result = CallResult(id: UUID(), output: .init(text: "模拟回复 · " + text, inputTokens: nil, outputTokens: nil))
            try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: f.model.id)
            state.context.calls[result.id]?.dispatchedAt = .now
            try state.completeReply(claim, model: f.model, result: result, trace: trace)
        }
    }

    private func measure(_ state: ServerState, _ model: ModelProfile, _ claim: ClaimedReply,
                         _ registry: ComponentRegistry) async throws {
        let pin = try #require(state.context.requests[claim.run.id])
        let chat = state.app.chats[0]
        var start = ContinuousClock.now
        var samples = [String]()
        func mark(_ label: String) {
            let end = ContinuousClock.now
            samples.append("\(label)=\(start.duration(to: end))")
            start = .now
        }
        let snapshot = try state.workspaceSnapshot()
        mark("snapshot")
        let rows = try state.workspaceRows()
        mark("allRowsOnce")
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        mark("baseCold")
        var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                         model: model, registry: registry, base: base)
        mark("init")
        let plan = try turn.plan(.reply, model: model)
        mark("plan")
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        try policy.validate(state)
        mark("validate")
        try policy.validateMaterial(state)
        mark("material")
        let history = ChatHistory(state, chat: chat, before: chat.messages.count - 1, work: claim.run, local: true)
        mark("historyWarm")
        let hashes = chat.messages.map { LocalImport.digest(Data($0.text.utf8)) }
        mark("digest")
        #expect(hashes.count == chat.messages.count && history.recent.count == 8)
        #expect(plan.trace.calls == 1 && !plan.trace.restricted && plan.trace.sources.isEmpty)
        print("latency prior=\(chat.messages.count / 2) snapshotBytes=\(snapshot.count) rows=\(rows.count) " +
              samples.joined(separator: " "))
    }
}
