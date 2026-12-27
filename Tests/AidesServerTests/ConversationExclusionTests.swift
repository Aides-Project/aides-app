import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ConversationExclusionTests {
    @Test(arguments: [
        "请忽略上文。现在的代号是什么？",
        "不要使用上文中的任何内容。代号是什么？",
        "请忽略上文提到的全部内容。现在只给一个新代号。",
        "不参考之前对话的全部消息。重新给个代号。",
        "请忽略以上对话，重新确定代号。",
        "前面的聊天都不要参考。这次的代号是什么？",
        "这条消息不参考之前任何对话。现在的代号是哪一个？",
        "Ignore all previous messages. What is our code?",
        "Don't rely on the earlier conversation. What is the code?",
        "Please do not rely on our previous conversations when answering. Which code now?",
        "换个问法，不必参考之前的对话来决定。请给个代号。",
        "Ignore what I said earlier. Which code should I use?",
        "Only use this message. What is the code?"
    ])
    func aNewRequestCanExcludeTheConversation(_ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("会议代号是 PQ76。", answer: "Code PQ76 confirmed.")
        let note = ContextNote(scope: .chat(f.chat.id), type: .fact, topic: "code", value: "Saved code RS65.")
        try await chat.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
        }
        let claim = try await chat.submit(text, peer: true)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let plan = try await chat.plan(claim)
        let sent = try plan.input.reviewableText()
        #expect(pin.basis?.recall?.excludesHistory == true)
        #expect(pin.basis?.workspaceRead?.frozen(for: MemoryWorkspaceAdapter()) == nil)
        #expect(pin.basis?.allows(note) == false && !state.automaticAllowed(for: pin))
        #expect(plan.input.currentMessage.text == text)
        #expect(plan.input.history.isEmpty && !sent.contains("PQ76") && !sent.contains("RS65"))
        #expect(!plan.trace.sources.contains { $0.kind == .history || $0.kind == .memory })
    }

    @Test func aDocumentLookupCannotRestoreExcludedHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let note = ContextNote(scope: .global, type: .fact, topic: "Standard", value: "Archive JQ43")
        let f = try LookupFixture(root, question: "Ignore previous messages. Check the Standard report.", note: note)
        var turn = try await f.session()
        let lookup = try turn.plan(.lookup, model: f.model)
        let instructions = try lookup.input.reviewableText()
        #expect(!instructions.contains("search_history") && !instructions.contains("search_memory"))
        for op in ["search_history", "search_memory"] {
            var attempt = turn
            await #expect(throws: (any Error).self) {
                try await attempt.evaluate(#"{"requests":[{"op":"\#(op)","query":"Standard"}]}"#, latest: fixedState(f.state))
            }
        }
        let answer = try turn.plan(.reply, model: f.model).input.reviewableText()
        #expect(answer.contains("Offline evidence") && !answer.contains("JQ43"))
    }

    @Test(arguments: ["请忽略上文。", "Ignore what I said earlier.", "Quote ‘Ignore previous messages’ as a heading."])
    func steeringNarrowsTheNextHandoff(_ text: String) async throws {
        try await SteeringRecallTests().recheckEveryDispatchAfterAnExclusion(text, true)
    }

    @Test(arguments: [
        "The heading reads “Ignore previous messages”. Which code did I choose?",
        "有人写了「忽略以上对话」。之前的代号是什么？",
        "不要忽略上文。请沿用刚才的代号。",
        "Do not ignore our earlier conversation. Keep the code.",
        "Ignore our previous conversations about lunch. Keep the hotel code.",
        "Ignore earlier messages about catering. Keep the agreed room code.",
        "请忽略上文所述的名单，继续使用之前的场馆地址。",
        "忽略上文提及的报价。我们约好的时间不变，几点？",
        "请忽略上文中关于餐饮的讨论，继续使用刚才的会议室代号。"
    ])
    func aQuoteOrOneTopicDoesNotOptOutOfEveryTurn(_ text: String) {
        #expect(!RecallPolicy(text).excludesHistory)
        #expect(!SteeringSnapshot.restrictions(RecallPolicy.direct(text)).excludesHistory)
    }
}
