import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Reuse the short-history stories but move all three original turns out
/// of the 24 KB tail. Being searchable does not inject an original into
/// a reply. Inspect native history separately from explicit read receipts.
struct OlderThreadTests {
    private func advance(_ chat: ContinuityConversation, _ distance: Int, varied: Bool = false) async throws {
        let material = [
            ("潮汐", "海面升降跟月球的引力有关。港湾形状和海底深浅会改变当地的潮差，潮水抵达各地的时间也不一样。"),
            ("shadows", "A lamp near a wall makes a small patch of light. Hold a leaf between them and move it toward the lamp. The shadow grows wider and its edges soften."),
            ("陶笛", "吹奏陶笛时，气流经过吹口，带动腔内空气振动。按住不同的孔可以改变音高。初学者不妨先用一个长音练习呼吸。"),
            ("seeds", "A bean swells as water enters its coat. A tiny root usually appears before the shoot. The seed leaves contain food that supports the new growth."),
            ("版画", "在木板上刻掉的部分通常不会沾到墨。把纸盖在着墨的木板上轻轻压实，揭开时，就会看到左右翻转的图案。"),
            ("tunnels", "A tunnel can carry trains through a hill without a steep climb. The walls resist pressure from the surrounding rock and drains carry groundwater away."),
            ("折纸", "裁一张正方形的纸，沿两条对角线分别折叠再展开。折痕相交的位置就是正中心。对齐四个角，能让折痕更加准确。"),
            ("echoes", "A shout in a canyon can return a moment later. The sound travels to the cliff and back. A nearby wall reflects it too quickly to hear a separate echo."),
            ("茶叶", "泡茶时水温会影响味道。把同样多的茶叶放在两个杯子里，用不同温度的水同时冲泡，过几分钟比较颜色和香气。"),
            ("books", "A folded sheet makes four pages. In a sewn book a stack of these sheets forms a section. The thread passes through the folds and joins the sections."),
            ("雨滴", "小雨滴在空中大致呈球形。雨滴变大后，空气阻力会把底面压平，继续变大就可能分裂，形状跟绘本中的水滴不同。"),
            ("magnets", "A compass needle is a tiny magnet balanced on a pin. Its painted tip points roughly north. A nearby magnet can turn it away from that direction."),
            ("轮轴", "门把手离铰链越远，开门需要的力就越小。可以轻轻推门板的中部，再推靠近边沿的位置，体会这两种做法的差别。"),
            ("sand", "A handful of sand may contain tiny pieces of shell and rock. Rounded grains have often rubbed against other grains on a long journey through water."),
            ("蜡烛", "蜡烛燃烧时，火焰附近的蜡先熔化。液态的蜡沿灯芯上升，受热变成蒸气，再与空气中的氧气反应，发出光和热。"),
            ("ice", "A floating ice cube displaces water equal to its weight. When the cube melts, the water fills that same volume, so the level stays nearly constant.")
        ]
        var bytes = 0
        for i in 0..<distance {
            let length = varied ? 3 + (i * 5) % 11 : 8
            let prompts = (0..<length).map { material[(i + (1 + 2 * (i / material.count)) * $0) % material.count] }
            let title = prompts.map(\.0).joined(separator: ", ")
            let request = i.isMultiple(of: 2) ? "给这一组科普词条各写一小段，保留原语言。\(title)"
                : "Write a short lesson for each heading in its original language. \(title)"
            let answer = prompts.map(\.1).joined(separator: "\n\n")
            bytes += answer.utf8.count
            try await chat.reply(request, answer: answer)
        }
        try #require(bytes > 24_000)
    }

    private func plans(_ chat: ContinuityConversation, question: String, old: [UUID]) async throws
            -> (ClaimedReply, [ContextPlan]) {
        let claim = try await chat.submit(question, peer: true)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let model = chat.fixture.model
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        try #require(Set(base.history.compactMap(\.sourceMessageID)).isDisjoint(with: old))
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: model,
                                            registry: chat.registry, base: base)
        let candidates = try fittedReplies(&session, model: model)
        for candidate in candidates {
            #expect(Set(candidate.input.history.compactMap(\.sourceMessageID)).isDisjoint(with: old))
            #expect(!candidate.input.blocks.contains { $0.kind == .history })
        }
        return (claim, candidates)
    }

    /// Exercise the production estimator and retry path. A local first
    /// assembly may still need trimming before a smaller template fits.
    private func fittedReplies(_ session: inout TurnSession, model: ModelProfile) throws -> [ContextPlan] {
        var wide = model, compact = model
        wide.contextLength = 32_768
        compact.contextLength = 16_384
        func fit(_ draft: ContextPlan, to profile: ModelProfile) throws -> ContextPlan {
            let budget = ContextBudget(model: profile, purpose: .reply)
            var plan = draft
            while !budget.accommodates(plan.input) {
                let trimmed = try plan.trimOptional()
                try #require(trimmed)
            }
            #expect(plan.input.history.count.isMultiple(of: 2))
            #expect(plan.trace.estimatedBytes == (try plan.input.inputBytes()))
            return plan
        }
        let normal = try fit(session.plan(.reply, model: wide), to: wide)
        let direct = try fit(session.plan(.reply, model: compact), to: compact)
        return [normal, direct, try fit(normal, to: compact)]
    }

    enum Story {
        case classTrip, ceramics, birdCount, ferry, orchestra, adoption

        var seed: (turns: [(String, String)], question: String) {
            switch self {
            case .classTrip: return everyday(.classTrip)
            case .ceramics: return everyday(.ceramics)
            case .birdCount: return everyday(.birdCount)
            case .ferry: return everyday(.ferry)
            case .orchestra: return revision(.orchestra)
            case .adoption: return revision(.adoption)
            }
        }

        private func everyday(_ story: EverydayThreadTests.Story) -> ([(String, String)], String) {
            (story.turns, story.question)
        }
        private func revision(_ story: DistanceEvidenceTests.Story) -> ([(String, String)], String) {
            (story.turns, story.question)
        }
    }

    @Test(arguments: [28, 64], [Story.classTrip, .ceramics, .birdCount, .ferry, .orchestra, .adoption])
    func preservesOriginalsOutsideTheRollingWindow(_ distance: Int, _ story: Story) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        var ids = [UUID]()
        var texts = [String]()
        for (user, answer) in story.seed.turns {
            let sent = try await chat.reply(user, peer: ids.count == 2, answer: answer)
            ids += [sent.claim.origin, sent.claim.run.id]
            texts += [user, answer]
        }
        try await advance(chat, distance)
        let (claim, variants) = try await plans(chat, question: story.seed.question, old: ids)
        let state = await chat.service.store.snapshot()
        let window = try await chat.verifyOriginals(claim, ordered: ids, retiring: ids[2])
        #expect(window.earlier.filter { ids.contains($0.id) }.map(\.text) == texts)
        for plan in variants {
            #expect(plan.trace.sources.isEmpty && !plan.input.blocks.contains { $0.kind == .history })
            #expect(plan.verifiedIDs.isEmpty && plan.dependencies.lookup.isEmpty && plan.trace.calls == 1)
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
        }
    }

    @Test(arguments: ["Translate “I accept your proposal.”", "I do not accept your proposal.",
                      "My cousin has an appointment tomorrow.", "New topic. I am going to the dentist."])
    func wordingAloneCannotLinkAnOlderProposal(_ line: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("Suggest a wood for the pavilion entrance arch.", answer: "Try alder.")
        let second = try await chat.reply(line, answer: "Already installed.")
        let statement = "Her private diagnosis is pending."
        let third = try await chat.reply(statement, answer: "Noted.")
        let next = try await chat.reply("Continue.", peer: true, answer: "OK.")
        #expect(next.plan.input.history.contains {
            $0.sourceMessageID == third.claim.origin && $0.role == .user && $0.text == statement
        })
        try await advance(chat, 28)
        let (_, variants) = try await plans(chat, question: "Which wood did I choose for the pavilion entrance arch?",
                                            old: [first.claim.origin, second.claim.origin, third.claim.origin])
        for plan in variants {
            #expect(!plan.trace.sources.contains { $0.label.contains("adoption") || $0.location.id == third.claim.origin })
            #expect(plan.verifiedIDs.isEmpty)
            #expect(try !plan.input.reviewableText().contains("private diagnosis"))
        }
    }

    @Test func anInterveningOneTurnAttachmentLeavesAGap() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("Suggest a wood for the pavilion entrance arch.", answer: "Try alder.")
        try await chat.reply("Use this one.", file: .init(name: "wood.txt", text: "private elm"), answer: "private oak")
        let third = try await chat.reply("I accept your suggestion.", answer: "Done.")
        try await advance(chat, 28)
        let (_, variants) = try await plans(chat, question: "Which wood did I choose for the pavilion entrance arch?",
                                            old: [first.claim.origin, third.claim.origin])
        for plan in variants {
            let text = try plan.input.reviewableText()
            #expect(!text.contains("private elm") && !text.contains("private oak"))
            #expect(!plan.trace.sources.contains { $0.label.contains("adoption") || $0.location.id == third.claim.origin })
            #expect(plan.input.attachments.isEmpty && plan.dependencies.lookup.isEmpty)
        }
    }
}

extension OlderThreadTests {
    @Test(arguments: ["We rented a studio for drawing lessons.", "I do not accept your suggestion."])
    func aPairOfPronounsDoesNotAuthorizeAnotherStory(_ next: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let opening = try await chat.reply("Suggest a wood for the pavilion entrance arch.", answer: "Try alder.")
        let response = try await chat.reply(next, answer: "Okay.")
        let separate = try await chat.reply("She pays 375 monthly for it.", answer: "Noted.")
        try await advance(chat, 28)
        let (_, variants) = try await plans(chat, question: "Which wood did I choose for the pavilion entrance arch?",
                                            old: [opening.claim.origin, response.claim.origin, separate.claim.origin])
        for plan in variants {
            let sources = plan.trace.sources.map(\.location.id)
            #expect(sources.isEmpty)
            #expect(try !plan.input.reviewableText().contains("375 monthly"))
        }
    }
}

extension OlderThreadTests {
    @Test(arguments: [28, 64])
    func aQuotedAlternativeCannotEraseAnActualAmendment(_ distance: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = distance == 28
            ? "Before the gallery opens, a friend and I are repairing the mobile in the courtyard of the textile museum. Each of its paper leaves is suspended from a separate hook, and I planned to buy white cotton thread for all the replacements."
            : "我给鹭岛码头的风铃订了浅蓝色棉绳。"
        let change = distance == 28 ? "Correction, use undyed linen instead." : "改用淡黄色的丝带。"
        let quote = distance == 28 ? "Translate “Correction, use bronze wire instead.”" : "例句‘改用白麻线。’翻译成英文。"
        let ask = distance == 28 ? "How should I hang the paper leaves on the textile museum mobile?"
                                 : "鹭岛码头的风铃现在准备用什么来挂？"
        let start = try await chat.reply(first, answer: "I can help you keep track.")
        let update = try await chat.reply(change, peer: true, answer: "I already ordered some.")
        let example = try await chat.reply(quote, answer: "Translated.")
        try await advance(chat, distance, varied: true)
        let ids = [start.claim.origin, update.claim.origin, example.claim.origin]
        let (claim, variants) = try await plans(chat, question: ask, old: ids)
        let history = try await chat.verifyOriginals(claim, ordered: ids)
        #expect(history.search(change).map(\.id) == [update.claim.origin])
        #expect(history.search(quote).map(\.id) == [example.claim.origin])
        for plan in variants {
            #expect(plan.trace.sources.isEmpty)
            #expect(plan.verifiedIDs.isEmpty && plan.dependencies.lookup.isEmpty)
        }
        let final = try #require(variants.last)
        try await chat.complete(claim, final)
        // Reopen by an explicit one-turn source choice, not a topic match.
        var selection = TurnSelection(revision: await chat.service.store.snapshot().contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.reference = update.claim.origin
        let chosen = try await chat.reply(ask, peer: true, selection: selection)
        let state = await chat.service.store.snapshot()
        let ref = try #require(chosen.plan.trace.sources.first { $0.location.id == update.claim.origin })
        #expect(ref.kind == .reference)
        guard case let .text(original) = try state.citation(chosen.claim.run.id, key: ref.id) else {
            Issue.record("Expected the original replacement to reopen")
            return
        }
        #expect(original == change)

        // In the same conversation the user makes a newer decision on
        // the other device. Old excerpts must not displace its native role.
        let latest = distance == 28 ? "I decided on silk for the textile museum mobile after all."
                                    : "鹭岛码头的风铃最终用细铁丝。"
        let newer = try await chat.reply(latest, peer: true, answer: "Noted.")
        let (followUp, following) = try await plans(chat, question: ask, old: ids)
        let snapshot = await chat.service.store.snapshot()
        for plan in following {
            #expect(plan.input.history.contains {
                $0.sourceMessageID == newer.claim.origin && $0.role == .user && $0.text == latest
            })
            #expect(!plan.trace.sources.contains { $0.location.id == example.claim.origin })
            let policy = DispatchPolicy(claim: followUp, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(snapshot)
        }
    }
}

extension OlderThreadTests {
    /// A fixed synthetic model proposal exercises the host. This does
    /// not measure whether an autonomous model chooses the right terms.
    @Test func explicitHistoryReadPinsBothRolesAndStopsAfterExclusion() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let proposal = "I suggest linden for the frame."
        let decision = "最后选榆木，先做样品。"
        let first = try await chat.reply("Suggest a wood for my picture frame.", answer: proposal)
        let second = try await chat.reply(decision, peer: true, answer: "Already installed.")
        try await chat.reply("Translate ‘Use beech instead.’", answer: "换成山毛榉。")
        for n in 1...6 {
            try await chat.reply("Practice notes \(n)", answer: String(repeating: "notes ", count: 815) + String(n))
        }
        let question = "Which wood did you suggest and what did I choose?"
        var selection = TurnSelection(revision: await chat.service.store.snapshot().contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.lookup = true
        let claim = try await chat.submit(question, peer: true, selection: selection)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let ids = [first.claim.run.id, second.claim.origin]
        try #require(Set(base.history.compactMap(\.sourceMessageID)).isDisjoint(with: ids))
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                            registry: chat.registry, base: base)
        let before = try session.plan(.reply, model: f.model)
        #expect(before.trace.sources.isEmpty && before.verifiedIDs.isEmpty)
        let menu = try session.plan(.lookup, model: f.model)
        #expect(try menu.input.reviewableText().contains("search_history"))
        let requests = ["linden", "榆木"].map { ["op": "search_history", "query": $0] }
        let action = try JSONEncoder().encode(["requests": requests])
        let outcome = try await session.evaluate(String(decoding: action, as: UTF8.self), latest: fixedState(state))
        try #require(outcome.gained && outcome.verified == 2 && outcome.missing == 0)
        let variants = try fittedReplies(&session, model: f.model)
        let exclusion = MemoryEdit(state.contextRevision ?? 0, .exclude(second.claim.origin, true))
        var withdrawn = state
        try withdrawn.editMemory(exclusion, device: f.peer)
        for plan in variants {
            let sources = plan.trace.sources.filter { $0.kind == .history }
            #expect(sources.map(\.location.id) == ids)
            #expect(plan.verifiedIDs == Set(ids) && plan.trace.restricted && plan.trace.localHistory == nil)
            let rows = plan.input.blocks.filter { $0.kind == .history }
            #expect(rows.map(\.citation) == sources.map(\.id))
            #expect(rows.map(\.text) == [proposal, decision])
            #expect(rows.first?.label.contains("unverified") == true && rows.last?.label.contains("user") == true)
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            #expect(throws: ApprovalExpired.self) { try policy.validate(withdrawn) }
        }
        let final = try #require(variants.last)
        try await chat.complete(claim, final, answer: "Checked.")
        let reopened = try await AidesService(host: chat.service.host)
        let snapshot = await reopened.store.snapshot()
        let refs = final.trace.sources.filter { $0.kind == .history }
        for (source, expected) in zip(refs, [proposal, decision]) {
            guard case let .text(text) = try snapshot.citation(claim.run.id, key: source.id) else {
                Issue.record("Expected the exact archived text")
                return
            }
            #expect(text == expected)
        }
        let key = try #require(refs.first { $0.location.id == second.claim.origin }?.id)
        let device = f.peer
        try await reopened.store.update {
            try $0.editMemory(.init($0.contextRevision ?? 0, .exclude(second.claim.origin, true)), device: device)
        }
        let revoked = await reopened.store.snapshot()
        #expect(throws: (any Error).self) { try revoked.citation(claim.run.id, key: key) }
    }
}
