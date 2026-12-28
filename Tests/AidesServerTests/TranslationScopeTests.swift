import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct TranslationScopeTests {
    @Test(arguments: [
        "我们当时给“Copper Path”选的译名是什么？",
        "你之前建议的“Copper Path”译法是什么？",
        "Which translation of “Copper Path” did we choose earlier?",
        "请只回答我上一条消息给“Copper Path”定的译名。",
        "前面那段里“Copper Path”的译名是什么？只告诉我名称。",
        "只翻译上一轮里关于“Copper Path”的这段文字。",
        "Translate the paragraph from my previous message about “Copper Path”.",
        "Only quote the line in my last message containing “Copper Path”."
    ])
    func quotedSubjectOfEarlierText(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let earlier = try await chat.reply("Copper Path 译为铜径，校样号 GC36。", answer: "OK.")
        let note = ContextNote(scope: .chat(f.chat.id), type: .fact, topic: "Copper Path", value: "Copper Path QC75")
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
        }
        let claim = try await chat.submit(question, peer: true)
        let plan = try await chat.plan(claim)
        var current = await chat.service.store.snapshot()
        let basis = try #require(current.context.requests[claim.run.id]?.basis)
        #expect(basis.recall?.excludesHistory == false)
        #expect(basis.lookupScope == .noToolsOrMethods)
        #expect(!basis.allows(note))
        #expect(try !plan.input.reviewableText().contains("QC75"))
        let rebuilt = try await chat.plan(claim)
        #expect(try rebuilt.input.reviewableText() == plan.input.reviewableText())
        #expect(plan.input.history.contains {
            $0.role == .user && $0.sourceMessageID == earlier.claim.origin && $0.text.contains("GC36")
        })
        #expect(plan.dependencies.lookup.isEmpty && plan.verifiedIDs.isEmpty)
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(current)
        try current.editMemory(.init(current.contextRevision ?? 0, .exclude(earlier.claim.origin, true)), device: f.peer)
        #expect(throws: ApprovalExpired.self) { try policy.validate(current) }
    }

    @Test(arguments: [
        "请只看本条消息。翻译上一轮提到的“Copper Path”。",
        "只翻译上一轮里关于“Copper Path”的这段文字。另查阅资料库。",
        "请翻译“只是上一轮对话里的一句话”。",
        "只翻译以下文本：我上一条消息说的是“Copper Path”。",
        "请只翻译我提供的这段话，上一轮里“Copper Path”的译名稍后再聊。",
        "仅根据本条消息回答上一轮“Copper Path”的译名。",
        "Translate “What did I say in my previous message?” into French.",
        "Translate this line: My last message was “Copper Path”.",
        "My last message mentioned “Copper Path”. Translate “Good night”.",
        "请为“Copper Path”想一个译名。",
        "请把“我们当时决定用什么译名？”译成英文。",
        "只根据本条消息回答我们当时给“Copper Path”选的译名。",
        "Translate “Did we use that translation earlier?” into Dutch.",
        "我上一条消息的译名有误。翻译“Good night”。",
        "Edit my previous message later. Translate “Copper Path”.",
        "Use only this message. Translate the previous paragraph about “Copper Path”."
    ])
    func suppliedTextDoesNotRequestHistory(_ text: String) {
        #expect(LookupScope(text) == .messageOnly)
    }

    @Test(arguments: [false, true])
    func exclusionsTakePrecedence(_ explicit: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("Copper Path 译为铜径，校样号 GC36。", answer: "OK.")
        let question = "Translate the paragraph from my previous message about “Copper Path”."
        let claim: ClaimedReply
        if explicit {
            let state = await chat.service.store.snapshot()
            let route = try #require(ChatModelRoute(f.model, in: state.app))
            var choice = TurnSelection(revision: try #require(state.contextRevision))
            choice.modelID = f.model.id
            choice.connectionID = route.connectionID
            choice.credentialRevision = route.credentialRevision
            choice.preferenceRevision = state.app.settings.preferenceRevision
            choice.messageOnly = true
            let input = NewMessage(text: question, modelID: f.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice, expectedRoute: route, requestID: UUID())
            _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
            claim = try #require(try await f.service.store.claimQueuedReply())
        } else {
            claim = try await chat.submit("Ignore previous messages. " + question, peer: true)
        }
        let plan = try await chat.plan(claim)
        #expect(plan.input.history.isEmpty)
        #expect(try !plan.input.reviewableText().contains("GC36"))
        #expect(plan.dependencies.lookup.isEmpty && plan.verifiedIDs.isEmpty)
        #expect(LookupScope(question, selectedOnly: true) == .noDiscovery)
    }
}
