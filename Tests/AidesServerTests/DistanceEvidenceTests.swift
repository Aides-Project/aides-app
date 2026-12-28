import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct DistanceEvidenceTests {
    enum Story {
        case orchard, orchestra, curtains

        var turns: [(String, String)] {
            switch self {
            case .orchard: [
                ("秋收义卖那两篮梨得安排个收货人。", "谁来拿这两篮梨？"),
                ("那两篮梨给陈雯，傍晚来取。", "好，傍晚取。"),
                ("收货人写错了，交给刘遥，时间不变。", "那就让陈雯来。")
            ]
            case .orchestra: [
                ("Sunday orchestra rehearsal needs a place to store the spare bows.", "Any preference?"),
                ("Put the bows in the narrow drawer under the counter.", "Noted."),
                ("Correction, use the wide one instead, same place.", "Understood.")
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
            }
        }
    }

    private func drift(_ chat: ContinuityConversation, count: Int) async throws {
        let answer = "A beam of light passes through a prism, splitting into many colors. Each color bends by a different angle as it enters the glass."
        for n in 0..<count {
            try await chat.reply("Optics exercise \(n). Explain dispersion in plain words.", answer: answer)
        }
    }

    @Test(arguments: [3, 19, 28, 64], [Story.orchard, .orchestra, .curtains])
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
        var plan = try await chat.plan(claim)
        let state = await chat.service.store.snapshot()
        var small = f.model
        small.contextLength = 4096
        let budget = ContextBudget(model: small, purpose: .reply)
        for fit in [false, true] {
            while fit && !budget.accommodates(plan.input) { try #require(try plan.trimOptional()) }
            let kept = plan.input.history.filter { $0.sourceMessageID.map(ids.contains) == true }
            #expect(kept.compactMap(\.sourceMessageID) == ids)
            #expect(kept.map(\.text) == story.turns.flatMap { [$0.0, $0.1] })
            #expect(kept.map(\.role) == [.user, .assistant, .user, .assistant, .user, .assistant])
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            var revoked = state
            try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(ids[2], true)), device: f.peer)
            #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
        }
    }
}
