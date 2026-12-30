import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ShortReplyEchoTests {
    struct Exchange: Sendable {
        let request: String
        let suggestion: String
        let followUp: String
        let answer: String
        let name: String
        var userSuppliedValue = false
    }

    // The answer is supplied by the fixture. A task that sounds unrelated
    // is not proof that the model produced the same label independently.
    @Test(arguments: [
        Exchange(request: "Suggest a name for the mural.", suggestion: "Zia.",
                 followUp: "Do not read the earlier messages.", answer: "The name is Zia.", name: "Zia"),
        Exchange(request: "Suggest a name for the mural.", suggestion: "Zia.",
                 followUp: "I picked Zia. Repeat my choice.", answer: "The name is Zia.", name: "Zia",
                 userSuppliedValue: true),
        Exchange(request: "给校刊起个名字。", suggestion: "晴岚", followUp: "请复述。",
                 answer: "晴岚", name: "晴岚"),
        Exchange(request: "给临时展台选一个名称。", suggestion: "银杉", followUp: "再说一遍，只给名称。",
                 answer: "银杉", name: "银杉"),
        Exchange(request: "给徒步队起个代号。", suggestion: "我建议叫澄江。",
                 followUp: "只要你上轮给的代号。", answer: "澄江。", name: "澄江"),
        Exchange(request: "Suggest a name for the mural.", suggestion: "Zia.",
                 followUp: "Just the name from your previous answer.", answer: "The name is Zia.", name: "Zia"),
        Exchange(request: "Pick a workshop alias.", suggestion: "The workshop alias is Nia.",
                 followUp: "What workshop alias did you suggest?", answer: "Nia.", name: "Nia"),
        Exchange(request: "请给手工课取个雅号。", suggestion: "照影", followUp: "只写你选的那个雅号。",
                 answer: "照影。", name: "照影"),
        Exchange(request: "给我一个笔名。", suggestion: "云竹。", followUp: "把前面的那个词单独列出来。",
                 answer: "云竹", name: "云竹"),
        Exchange(request: "Choose a pet name.", suggestion: "Pip.", followUp: "Give me that one alone.",
                 answer: "Pip", name: "Pip"),
        Exchange(request: "Suggest a winter issue title.", suggestion: "Snow", followUp: "Give me the winter issue title only.",
                 answer: "Snow.", name: "Snow"),
        Exchange(request: "Pick a name for the new ferry.", suggestion: "Mira.",
                 followUp: "What name did you pick for the new ferry?", answer: "Mira.", name: "Mira"),
        Exchange(request: "Choose a name for the ferry.", suggestion: "Mira.",
                 followUp: "What about a name for a different ferry?", answer: "Mira.", name: "Mira"),
        Exchange(request: "给手工课起个名字。", suggestion: "照影", followUp: "给另一门手工课起个名字。",
                 answer: "照影。", name: "照影"),
        Exchange(request: "Pick a name for a new puppy.", suggestion: "May", followUp: "Give me the fifth month in English.",
                 answer: "May", name: "May"),
        Exchange(request: "给校刊起个名字。", suggestion: "晴岚", followUp: "另一本画册叫晴岚，只给画册名。",
                 answer: "晴岚", name: "晴岚", userSuppliedValue: true),
        Exchange(request: "Suggest a pen name.", suggestion: "May.", followUp: "Which month follows April?",
                 answer: "May.", name: "May"),
        Exchange(request: "Give the boat a name.", suggestion: "Mer",
                 followUp: "The heading was “Repeat that”. What is the French word for sea?",
                 answer: "Mer", name: "Mer"),
    ])
    func assistantOnlySuggestion(_ sample: Exchange) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply(sample.request, answer: sample.suggestion)
        let next = try await chat.reply(sample.followUp, peer: true, answer: sample.answer)
        // The preceding user never supplied this name. Only the fitted
        // assistant message could have provided it in the first pair.
        let occurrences = next.plan.input.history.filter { $0.text.contains(sample.name) }
        try #require(occurrences.count == 1)
        try #require(occurrences.first?.role == .assistant && occurrences.first?.sourceMessageID == first.claim.run.id)
        let ordinary = try await chat.reply("The courier uses route JR38.", answer: "Noted.")
        try #require(ordinary.plan.input.history.contains {
            $0.sourceMessageID == next.claim.run.id && $0.text == sample.answer
        })
        let before = await f.service.store.snapshot()
        #expect(next.plan.input.currentMessage.text == sample.followUp)
        #expect(sample.followUp.contains(sample.name) == sample.userSuppliedValue)
        let links = before.context.requests[next.claim.run.id]?.echoOrigins
        #expect(links == (sample.userSuppliedValue ? nil : [first.claim.run.id]))
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .exclude(first.claim.origin, true)), device: f.peer)
        }
        let final = try await chat.reply("Review the earlier names in this chat.", answer: "Done.")
        let ids = Set(final.plan.input.history.compactMap(\.sourceMessageID))
        #expect(!ids.contains(first.claim.origin) && !ids.contains(first.claim.run.id))
        #expect(ids.contains(next.claim.run.id) == sample.userSuppliedValue)
        #expect(ids.contains(ordinary.claim.origin) && ids.contains(ordinary.claim.run.id))
        #expect(try final.plan.input.reviewableText().contains(sample.name) == sample.userSuppliedValue)
    }

    @Test(arguments: [false, true], [false, true])
    func legacySameFieldReplyWithoutCopyMetadata(excluded: Bool, proposal: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = proposal ? try await chat.reply("给夜班组员想一个代称。", answer: "若岚")
                             : try await chat.reply("录音棚的夜班负责人是若岚。", answer: "好的。")
        let claim = try await chat.submit(proposal ? "仅写你给的那个代称。" : "录音棚的夜班负责人是谁？", peer: true)
        let plan = try await chat.plan(claim)
        try #require(plan.input.history.contains { $0.sourceMessageID == first.claim.origin })
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        let gateway = ModelGateway(host: f.service.host, store: f.service.store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let sent = try await gateway.invoke(policy)
        let result = CallResult(id: sent.id, output: .init(text: "若岚", inputTokens: nil, outputTokens: nil))
        // Complete through the older store interface, before fitted history
        // was supplied. Removing metadata once sealed is correctly rejected.
        try await f.service.store.update { state in
            try policy.validate(state, verifyFiles: false)
            try state.completeReply(claim, model: policy.model, result: result, trace: plan.trace)
        }
        let other = try await chat.reply("我另一篇小说的主人公也叫若岚。", answer: "若岚")
        let task = claim.run.id
        let legacy = await f.service.store.snapshot()
        let request = try #require(legacy.context.requests[task])
        try #require(request.echoOrigins == nil && request.echoDigest == nil)
        let reopened = try await AidesService(host: f.service.host)
        if excluded {
            try await reopened.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision, .exclude(first.claim.origin, true)), device: f.peer)
            }
        }
        let input = NewMessage(text: "回看这段聊天里的人名。", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: nil)
        _ = try await reopened.message(in: f.chat.id, input: input, deviceID: f.owner)
        let finalClaim = try #require(try await reopened.store.claimQueuedReply())
        let state = await reopened.store.snapshot()
        let prepared = try ChatContextPreparation.prepare(work: finalClaim.run, model: f.model, snapshot: state)
        let ids = Set(prepared.history.compactMap(\.sourceMessageID))
        #expect(ids.contains(first.claim.origin) == !excluded)
        #expect(ids.contains(task) == !excluded)
        #expect(ids.contains(other.claim.origin) && ids.contains(other.claim.run.id))
    }
}
