import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct DistanceEvidenceTests {
    enum Story {
        case orchard, orchestra, curtains, adoption

        var turns: [(String, String)] {
            switch self {
            case .orchard: [
                ("秋收义卖那两篮梨得安排个收货人。", "谁来拿这两篮梨？"),
                ("那两篮梨给陈雯，傍晚来取。", "好，傍晚取。"),
                ("收货人写错了，交给刘遥，时间不变。", "那就让陈雯来。")
            ]
            case .orchestra: [
                ("Sunday orchestra rehearsal needs a place to store the spare bows.", "Any preference?"),
                ("The bows belong in the narrow drawer under the counter.", "Noted."),
                ("Correction, use the wide one instead, same place.", "Understood.")
            ]
            case .adoption: [
                ("周末旧书集市，谁来负责搬运展板？", "我建议请单颖。"),
                ("我采纳你的建议。", "明白。"),
                ("改为许怡，时间不变。", "周末旧书集市的展板搬运由许怡负责。")
            ]
            case .curtains: [
                ("小剧场落幕后，谁负责收好布景和幕布？", "我可以记下交接安排。"),
                ("For the curtains, Dev will be there after lunch.", "小剧场的幕布由 Dev 负责。"),
                ("Correction, ask Helen instead of Dev.", "好的。")
            ]
            }
        }

        var question: String {
            switch self {
            case .orchard: "秋收义卖的两篮梨谁来收货，几点来？"
            case .orchestra: "For Sunday orchestra rehearsal, where should I put the spare bows?"
            case .curtains: "小剧场落幕后，幕布该交给谁？"
            case .adoption: "周末旧书集市搬运展板的人，我先接受了哪条建议，后来又交给了谁？"
            }
        }
    }

    private func drift(_ chat: ContinuityConversation, count: Int) async throws {
        let answer = "A beam of light passes through a prism, splitting into many colors. Each color bends by a different angle as it enters the glass."
        for n in 0..<count {
            try await chat.reply("Optics exercise \(n). Explain dispersion in plain words.", answer: answer)
        }
    }

    @Test(arguments: [3, 19, 28, 64], [Story.orchard, .orchestra, .curtains, .adoption])
    func theOriginalAndTheCorrectionSurviveAnotherTemplateFit(_ distance: Int, _ story: Story) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        var ids = [UUID]()
        for (user, answer) in story.turns {
            let sent = try await chat.reply(user, peer: ids.count == 2, answer: answer)
            ids += [sent.claim.origin, sent.claim.run.id]
        }
        try await drift(chat, count: distance)
        let claim = try await chat.submit(story.question, peer: true)
        let window = try await chat.verifyOriginals(claim, ordered: ids, retiring: ids[2])
        #expect(window.recent.filter { ids.contains($0.id) }.map(\.text) == story.turns.flatMap { [$0.0, $0.1] })
        var plan = try await chat.plan(claim)
        let state = await chat.service.store.snapshot()
        var small = f.model
        small.contextLength = 4096
        let budget = ContextBudget(model: small, purpose: .reply)
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                            registry: chat.registry, base: base)
        let direct = try session.plan(.reply, model: small)
        let ordinary = plan
        while !budget.accommodates(plan.input) { try #require(try plan.trimOptional()) }
        for plan in [ordinary, direct, plan] {
            let kept = plan.input.history.compactMap(\.sourceMessageID)
            #expect(kept == Array(window.recent.suffix(kept.count).map(\.id)))
            #expect(kept.count.isMultiple(of: 2) && !kept.isEmpty)
            if distance == 3 { #expect(kept.filter(ids.contains) == ids) }
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            if kept.contains(ids[2]) {
                var revoked = state
                try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(ids[2], true)), device: f.peer)
                #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
            }
        }
    }
}

extension DistanceEvidenceTests {
    @Test(arguments: ["The picnic on Sunday will use the field tent.",
                      "Translate “Put the spare bows under the counter.”",
                      "New topic. Rent another building on Sunday."])
    func neighboringTopicsAndQuotesDoNotAcquirePriority(_ independent: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let setup = Story.orchestra.turns[0]
        try await chat.reply(setup.0, answer: "The desk is available.")
        try await chat.reply(independent, answer: "All right.")
        let detached = try await chat.reply("Correction, let Peyton handle it instead.", answer: "Fine.")
        try await drift(chat, count: 19)
        let claim = try await chat.submit(Story.orchestra.question)
        var plan = try await chat.plan(claim)
        var small = f.model
        small.contextLength = 4096
        while !ContextBudget(model: small, purpose: .reply).accommodates(plan.input) {
            try #require(try plan.trimOptional())
        }
        #expect(!plan.input.history.contains { $0.sourceMessageID == detached.claim.origin })
        #expect(try !plan.input.reviewableText().contains("Peyton"))
    }

    @Test func aOneTurnAttachmentStillBreaksTheChain() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let setup = Story.orchestra.turns[0]
        try await chat.reply(setup.0, answer: setup.1)
        try await chat.reply(Story.orchestra.turns[1].0, file: .init(name: "private.txt", text: "Cabinet XK99"),
                             answer: "Personal drawer XK99.")
        try await chat.reply(Story.orchestra.turns[2].0, answer: "Fine.")
        try await drift(chat, count: 19)
        let plan = try await chat.plan(chat.submit(Story.orchestra.question, peer: true))
        let body = try plan.input.reviewableText()
        #expect(!body.contains("XK99") && !body.contains("narrow drawer"))
        #expect(plan.verifiedIDs.isEmpty)
    }
}

extension DistanceEvidenceTests {
    @Test func quotingAValueDoesNotHideADirectCorrection() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let initial = "For Tuesday choir rehearsal, the spare tambourines belong in “upper storage”."
        let change = "Correction, use “back storage” instead."
        let first = try await chat.reply(initial, answer: "Noted.")
        let second = try await chat.reply(change, answer: "Thanks.")
        try await drift(chat, count: 19)
        let claim = try await chat.submit("Where are the spare tambourines for Tuesday choir rehearsal?")
        var plan = try await chat.plan(claim)
        var small = f.model
        small.contextLength = 4096
        while !ContextBudget(model: small, purpose: .reply).accommodates(plan.input) {
            try #require(try plan.trimOptional())
        }
        let window = try await chat.verifyOriginals(claim, ordered: [first.claim.origin, second.claim.origin])
        let kept = plan.input.history.compactMap(\.sourceMessageID)
        #expect(kept == Array(window.recent.suffix(kept.count).map(\.id)))
    }
}
