import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// An answer that preserves the user's earlier response but drops a later
/// correction cannot distinguish which part of the decision was withdrawn.
struct ActiveDecisionTests {
    enum Case: CaseIterable {
        case current, archived, history, rejected, independent, quoted
        case sameField, recollection, namedWithdrawal, oneAside, threeAsides
        case recall, differentTarget
    }

    @Test(arguments: Case.allCases)
    func keepTheLaterDecisionWithItsQualification(_ example: Case) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let offer = example == .sameField ? "I recommend slate for the roof covering." :
            "I recommend slate for the market shelter roof covering."
        let request = try await chat.reply("Suggest a roof covering for the market shelter.", answer: offer)
        let stance = example == .rejected ? "I reject your suggestion. Keep the clay tiles." : "I accept your suggestion."
        let response = try await chat.reply(stance, peer: true, answer: "OK.")
        let review = example == .recall || example == .differentTarget
        if example == .archived {
            for n in 0..<6 {
                try await chat.reply("Write a study of light \(n).",
                                     answer: String(repeating: "Thin clouds drift across a copper sky. ", count: 110))
            }
        } else if !review {
            try await chat.reply("我的瓷杯要印一枝柳叶。", answer: "好。")
        }
        if example == .oneAside || example == .threeAsides {
            let other = ["How tall do the prairie grasses grow?", "Where do martens live?", "Do oaks lose their leaves?"]
            for (i, prompt) in other.enumerated() {
                let repeats = i == 0 || example == .threeAsides
                try await chat.reply(prompt, answer: repeats ? "The market shelter roof covering was tin." : "I am not sure.")
            }
        }
        let change = "I changed the market shelter roof covering to shingles and the railings to cast iron."
        let text: String = switch example {
        case .recall: "Change it to shingles. Paint the railings black."
        case .differentTarget: "Change the playground roof covering to tin. Paint the railings black."
        case .sameField, .independent: "I changed the playground roof covering to tin and the railings to glass."
        case .quoted: "A leaflet says “\(change)” This is an example."
        default: change
        }
        let revision = try await chat.reply(text, answer: "Noted.")
        let limit = example == .namedWithdrawal || review ? "Undo the change to the market shelter roof covering. Keep the railings." :
            "Undo the change to the railings. Keep the new roof covering."
        let undo = try await chat.reply(limit, peer: true, answer: "OK.")
        if example == .recollection {
            try await chat.reply("My first sketch had slate as the market shelter roof covering.", answer: "Noted.")
        }
        if example == .history {
            try await chat.reply("Last year I wrote ‘slate for the market shelter roof covering’ as a draft.", answer: "OK.")
        }
        if review {
            try await verify(chat, "Please recall our market shelter roof covering discussion. Which change did I withdraw?",
                             required: [request.claim.origin, request.claim.run.id, response.claim.origin] +
                                (example == .recall ? [revision.claim.origin] : []) + [undo.claim.origin],
                             unrelated: example == .recall ? [] : [revision.claim.origin], revoke: undo.claim.origin)
            return
        }
        let ask = example == .history
            ? "From your suggestion to my latest change, how did the market shelter roof covering evolve?"
            : "Which roof covering did I choose for the market shelter?"
        let control = example == .independent || example == .sameField || example == .quoted
        let early = [request.claim.origin, request.claim.run.id, response.claim.origin]
        let later = [revision.claim.origin, undo.claim.origin]
        let required = (control || example == .history ? early : []) + (control ? [] : later)
        try await verify(chat, ask, required: required, unrelated: control ? later : [],
                         revoke: control ? response.claim.origin : revision.claim.origin)
    }

    @Test(arguments: [false, true])
    func anOldProposalDoesNotOverrideARevisionOnAnotherDevice(_ history: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let offer = try await chat.reply("芦苇荡码头的护栏涂料推荐哪一种？", answer: "芦苇荡码头的护栏涂料建议用木蜡油。")
        let yes = try await chat.reply("我接受你的建议。", answer: "好。")
        try await chat.reply("给临河餐厅的栏杆刷白漆。", answer: "好的。")
        let update = try await chat.reply("芦苇荡码头的护栏涂料改用桐油，告示牌换成灰色。", peer: true, answer: "OK.")
        let limited = try await chat.reply("只撤回告示牌的改动，护栏仍用新方案。", answer: "好。")
        try await chat.reply("画册引用了“芦苇荡码头的护栏涂料建议用木蜡油”这句旧话。", answer: "知道了。")
        let ask = history ? "芦苇荡码头的护栏涂料，从推荐到最后经历了哪些变更？" : "芦苇荡码头的护栏涂料最后用什么？"
        let prior = history ? [offer.claim.origin, offer.claim.run.id, yes.claim.origin] : []
        try await verify(chat, ask, required: prior + [update.claim.origin, limited.claim.origin],
                         unrelated: [], revoke: limited.claim.origin)
    }

    private func verify(_ chat: ContinuityConversation, _ ask: String, required: [UUID],
                        unrelated: [UUID], revoke: UUID) async throws {
        for day in 0..<14 {
            let note = String(repeating: "The valley was quiet. A marmot emerged from a burrow, then vanished between the rocks. ", count: 11)
            try await chat.reply("Valley survey \(day)\n" + note, answer: "OK.")
        }
        let claim = try await chat.submit(ask, peer: true)
        try await chat.verifyOriginals(claim, ordered: required, others: unrelated, retiring: revoke)
    }
}

extension ActiveDecisionTests {
    @Test func aSharedHeadingDoesNotEraseTheObjectNamedAfterIt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let offer = try await chat.reply("春季集市，北棚的檐口推荐刷什么颜色？", answer: "春季集市，北棚的檐口建议用银色。")
        let yes = try await chat.reply("我接受你的建议。", answer: "好。")
        let other = try await chat.reply("春季集市，南棚的檐口改成黑色，地板换成竹板。", answer: "好。")
        let withdrawal = try await chat.reply("只撤回地板的改动，檐口保持新颜色。", answer: "好。")
        try await verify(chat, "春季集市，北棚的檐口最终刷什么颜色？",
                         required: [offer.claim.origin, offer.claim.run.id, yes.claim.origin],
                         unrelated: [other.claim.origin, withdrawal.claim.origin], revoke: yes.claim.origin)
    }
}
