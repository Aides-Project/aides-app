import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Match authorized messages, roles and complete wording. An assistant's
/// proposal does not prove the user chose it, even when the turns touch.
struct DecisionTrailTests {
    private func fill(_ chat: ContinuityConversation, archive: Bool) async throws {
        for day in 0..<(archive ? 30 : 15) {
            let note = String(repeating: "A gentle breeze swept through the pines. I saw a fox along the trail and paused at dusk. ", count: 11)
            try await chat.reply("Forest diary \(day)\n" + note, answer: "Thanks.")
        }
    }

    private func check(_ chat: ContinuityConversation, ask: String, required: [UUID],
                       exclude: UUID? = nil, retire: UUID? = nil) async throws {
        let f = chat.fixture
        let claim = try await chat.submit(ask, peer: true)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let thread = try #require(state.app.chats.first { $0.id == f.chat.id })
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                             registry: chat.registry, base: base)
        var small = f.model
        small.contextLength = 4096
        var large = f.model
        large.contextLength = 8192
        let normal = try session.plan(.reply, model: large)
        let narrow = try session.plan(.reply, model: small)
        var refit = normal
        while !ContextBudget(model: small, purpose: .reply).accommodates(refit.input) {
            try #require(try refit.trimOptional())
        }
        for (label, plan) in [("8192", normal), ("4096", narrow), ("refit", refit)] {
            let sources = plan.trace.sources.filter { $0.kind == .history }
            let sent = sources.map(\.location.id) + plan.input.history.compactMap(\.sourceMessageID)
            for id in required {
                let message = try #require(thread.messages.first { $0.id == id })
                let role = message.role == .user ? "user" : "assistant"
                if let reference = sources.first(where: { $0.location.id == id }) {
                    #expect(reference.location.version > 0 && reference.label.contains(role))
                    #expect(plan.input.blocks.contains { $0.citation == reference.id && $0.text == message.text })
                } else {
                    let original = plan.input.history.first { $0.sourceMessageID == id }
                    #expect(original?.text == message.text && original?.role.rawValue == role,
                            "\(label) omitted \(role) \(message.text)")
                }
            }
            #expect(sent.filter(required.contains) == required, "\(label) must keep original order")
            if let exclude { #expect(!sent.contains(exclude), "\(label) unrelated neighbour") }
            #expect(!sources.contains { $0.label.contains("adoption request") || $0.label.contains("requested version") })
            #expect(plan.verifiedIDs.isEmpty && plan.dependencies.lookup.isEmpty && plan.trace.calls == 1)
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            if let retire, sent.contains(retire) {
                var revoked = state
                try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(retire, true)), device: f.owner)
                #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
            }
        }
    }

    @Test(arguments: [false, true], ["No, stick with the willow instead.", "That works, but only on the top edge.",
                                     "The dancers need a larger rehearsal room."])
    func anEarlierProposalDoesNotStandInForTheUser(_ archive: Bool, _ response: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let suggestion = try await chat.reply("Suggest a border for the copper sunrise mural.",
                                              answer: "For the copper sunrise mural I suggest a bead border.")
        let follow = try await chat.reply(response, peer: true, answer: "OK.")
        try await fill(chat, archive: archive)
        let unrelated = response.hasPrefix("The dancers")
        var ids = [suggestion.claim.origin, suggestion.claim.run.id]
        if !unrelated { ids.append(follow.claim.origin) }
        try await check(chat, ask: "Which border did I choose for the copper sunrise mural?", required: ids,
                        exclude: unrelated ? follow.claim.origin : nil, retire: unrelated ? nil : follow.claim.origin)
    }

    @Test func aLaterNoteOnTheSameObjectDoesNotEraseAFieldWithdrawal() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        var ids = [UUID]()
        for line in ["石桥夜游的手绘地图用靛蓝封面，小路画白线。", "石桥夜游的手绘地图封面改成棕色，小路换成红线。",
                     "撤销小路那项，封面不动。"] {
            let turn = try await chat.reply(line, answer: "好的。")
            ids.append(turn.claim.origin)
        }
        try await chat.reply("石桥夜游的手绘地图需要折起来，方便放进口袋。", answer: "好的。")
        try await fill(chat, archive: false)
        try await check(chat, ask: "石桥夜游的手绘地图上，小路该画什么线？", required: ids, retire: ids.last)
    }

    @Test func anExampleCannotDisplaceAnIndependentRetest() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("The cellar skylight leaked during my first hose test.", answer: "OK.")
        let changed = try await chat.reply("For the second hose test on the cellar skylight I tightened the flashing.", answer: "OK.")
        let result = try await chat.reply("这次一滴水也没进去，里边保持干燥。", peer: true, answer: "知道了。")
        try await chat.reply("The handbook says “The cellar skylight failed the second hose test.” That's a sample.", answer: "OK.")
        try await fill(chat, archive: false)
        try await check(chat, ask: "What happened during the second hose test on the cellar skylight?",
                        required: [changed.claim.origin, result.claim.origin], retire: result.claim.origin)
    }
}

extension DecisionTrailTests {
    @Test(arguments: [8, 24, 27])
    func anArchivedOfferKeepsTheUsersActualReplyAcrossTheSearchBoundary(_ pages: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let offer = try await chat.reply("请帮我挑一个花市招牌的底色。", answer: "建议花市招牌的底色用孔雀蓝。")
        let reply = try await chat.reply("好，就用这个，但只印一份样稿。", peer: true, answer: "明白。")
        for day in 0..<pages {
            try await chat.reply("日记练习 \(day)", answer: String(repeating: "A cold breeze moves over the ridge. ", count: 95))
        }
        try await check(chat, ask: "花市招牌的底色最后怎么定的？", required: [
            offer.claim.origin, offer.claim.run.id, reply.claim.origin
        ], retire: reply.claim.origin)
    }

    @Test(arguments: ["风筝巡游的岗亭最终定在哪里？", "风筝巡游的岗亭值守还要注意什么要求？"], [false, true])
    func eitherFocusKeepsThePartialWithdrawal(_ question: String, _ movedAgain: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        var ids = [UUID]()
        for line in ["风筝巡游的岗亭设在西坡，值守须穿黄背心。", "把岗亭位置改到东湾，值守时改穿白外套，务必两人同行。",
                     "撤回位置的调整。值守要求保持不变。"] {
            let turn = try await chat.reply(line, answer: "好。")
            ids.append(turn.claim.origin)
        }
        let note = movedAgain ? "风筝巡游的岗亭改设新街口。" : "风筝巡游的岗亭装好了一块遮阳板。"
        let latest = try await chat.reply(note, answer: "知道了。")
        let withdrawal = ids.last
        if movedAgain && question.contains("哪里") { ids.append(latest.claim.origin) }
        try await fill(chat, archive: false)
        try await check(chat, ask: question, required: ids, retire: withdrawal)
    }
}
