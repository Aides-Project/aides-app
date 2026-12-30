import AidesCore
import Testing
@testable import AidesServer

struct TermHistoryTests {
    // Asking for one short answer doesn't limit the provenance of that answer.
    @Test(arguments: [
        "“Fog Lane”最后采用的译名是什么？只回答译名。",
        "请只回答我为“Fog Lane”定过的译名。",
        "“Fog Lane”，你当时建议用哪个译名？",
        "你当时怎么翻译“Fog Lane”的？只写译名。",
        "只回译名。我们把“Fog Lane”译成了什么？",
        "How did you translate “Fog Lane” last time? Just the title.",
        "For “Fog Lane”, what was my original translation?",
        "Which of your earlier translations of “Fog Lane” did I approve?",
        "只根据本轮消息翻译“Fog Lane”。只答译名。",
        "仅根据本条消息回答“Fog Lane”最后采用的译名是什么？",
        "请把“你当时怎么翻译这条街名的？”译成英文。",
        "我们当时没给“Fog Lane”定过译名。请现在取一个。",
        "“Fog Lane”，请给一个新译名。",
        "Use only this message. How did you translate “Fog Lane” last time?",
        "Translate “What was my original translation?” into Chinese.",
        "We never agreed on a translation for “Fog Lane”. Give a new one.",
        "Please suggest a translation of “Fog Lane”. Just the name."
    ])
    func pastNamingKeepsBothRolesWithinTheChat(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let original = try await chat.reply("Fog Lane 的译名我选雾巷，索引 JG72。", answer: "我建议译成薄雾里，索引 VF46。")
        let note = ContextNote(scope: .chat(f.chat.id), type: .fact, topic: "Fog Lane", value: "Fog Lane RH94")
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
        }
        let claim = try await chat.submit(question, peer: true)
        let state = await chat.service.store.snapshot()
        let basis = try #require(state.context.requests[claim.run.id]?.basis)
        let plan = try await chat.plan(claim)
        let saved = try #require(state.context.notes[note.id])
        #expect(basis.allows(saved) && basis.defaultTools && basis.lookupScope == .standard)
        #expect(plan.input.currentMessage.text == question)
        #expect(plan.input.history.compactMap(\.sourceMessageID) == [original.claim.origin, original.claim.run.id])
        #expect(!plan.trace.sources.contains { $0.location.id == note.id })
        #expect(try !plan.input.reviewableText().contains("RH94"))
        #expect(plan.input.history.contains {
            $0.role == .user && $0.sourceMessageID == original.claim.origin && $0.text.contains("JG72")
        })
        #expect(plan.input.history.contains { $0.role == .assistant && $0.text.contains("VF46") })
        #expect(plan.dependencies.lookup.isEmpty && plan.verifiedIDs.isEmpty)
        try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
    }
}
