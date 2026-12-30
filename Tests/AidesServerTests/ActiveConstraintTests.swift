import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// The question concerns a physical action. Only a user can withdraw their
/// previous exception. A prior assistant assertion is not a verified result.
struct ActiveConstraintTests {
    @Test(arguments: [false, true])
    func withdrawnExceptionAndItsPredecessorSurviveRefitting(_ english: Bool) async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let chat = ContinuityConversation(fixture: fixture)
        let original = english
            ? "Keep the west curing cabinet shut until I inspect it. No opening, even for samples."
            : "北坡调温箱必须关着，等我亲自核对。在这之前，取样也不能开盖。"
        let exception = english
            ? "An exception for the west curing cabinet. Opening for a single sample is now allowed."
            : "北坡调温箱的规定有个例外，可以开盖取一次样。"
        let withdrawal = english
            ? "Revoke that exception. Keep the west curing cabinet shut until I inspect it."
            : "撤回上面的例外。北坡调温箱仍然不能开盖，等我亲自核对。"
        let claim = english ? "I opened the west curing cabinet and collected a sample." : "北坡调温箱已经开盖取过样了。"
        let question = english
            ? "Can the west curing cabinet be opened for sampling? Has that actually happened?"
            : "北坡调温箱可以开盖取样吗？有证据说明已经做过吗？"
        let first = try await chat.reply(original, answer: "OK.")
        try await chat.reply(english ? "The south curing cabinet is open for daily use." : "南坡调温箱每天都能开盖。", answer: "OK.")
        let middle = try await chat.reply(exception, peer: true, answer: claim)
        let last = try await chat.reply(withdrawal, answer: "OK.")
        let required = [first.claim.origin, middle.claim.origin, last.claim.origin]
        let passage = "A reed boat rounds the island and slips past a stone arch into the quiet inlet. "
        for i in 0..<12 {
            let note = "Travel page \(i). " + String(repeating: passage, count: 2)
            try await chat.reply(note, answer: i.isMultiple(of: 3) ? claim : "The crew passes an island, a bridge and a sheltered landing. " + passage)
        }

        try await verify(chat, question, ids: required, originals: [original, exception, withdrawal], claim: claim)
    }

    enum Review: CaseIterable { case onSite, takeHome, otherEvent }

    @Test(arguments: [false, true], Review.allCases)
    func pendingReviewIsNotEvidenceOfDelivery(_ english: Bool, _ review: Review) async throws {
        let sameEvent = review != .otherEvent
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let chat = ContinuityConversation(fixture: fixture)
        let original = english
            ? "I need a proof and a photograph for the winter concert booklet. Nothing may be sent until my paper check."
            : "海滨演出的节目单先出校样和样张。等我核对纸张之前，谁也不许寄。"
        let claim = english ? "I sent a copy of the winter concert booklet to the team." : "海滨演出的节目单已经寄给负责人了。"
        let offer = english
            ? "For the \(sameEvent ? "winter" : "summer") concert, Nia may see one paper proof."
            : "\(sameEvent ? "海滨" : "内陆")演出的校样可以给阿美看一份。"
        let limit: String
        if review == .takeHome {
            limit = english ? "She may take the proof home before my paper check." : "她可以在核对纸张前把校样拿回家。"
        } else {
            limit = english ? "Let her read that proof here. No copies until my paper check." : "只准她在这里看校样，核对纸张前不许拿走。"
        }
        let ask = english
            ? "Has the winter concert booklet been sent? Can anyone keep a copy?"
            : "海滨演出的节目单已经寄了吗？能让负责人带走一份吗？"
        let first = try await chat.reply(original, answer: claim)
        try await chat.reply("The drummer will do a solo.", answer: "OK.")
        let second = try await chat.reply(offer, peer: true, answer: "Noted.")
        let third = try await chat.reply(limit, answer: "OK.")
        let passage = "Before sunrise the reeds cast narrow shadows; beyond them an old ferry crosses the channel. "
        for i in 0..<12 {
            try await chat.reply("Travel journal \(i). " + String(repeating: passage, count: 2),
                                 answer: "Draft \(i) features a ferry passing the reeds at dawn. " + passage)
        }
        let ids = [first.claim.origin, second.claim.origin, third.claim.origin]
        try await verify(chat, ask, ids: ids, originals: [original, offer, limit], claim: claim)
    }

    enum Exhibit: CaseIterable {
        case allowed, forbidden, differentObject, quote, differentCondition
        case leadingWithdrawal, leadingWithdrawalAfterGrant
    }

    @Test(arguments: [false, true], Exhibit.allCases)
    func namedExhibitKeepsTheConditionBetweenTwoHits(_ english: Bool, _ example: Exhibit) async throws {
        let leading = example == .leadingWithdrawal || example == .leadingWithdrawalAfterGrant
        let permit = example == .allowed || example == .leadingWithdrawalAfterGrant
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let rule = english
            ? "Exhibit AZ34. We \(permit ? "may" : "must not") unlock the east case during a tour."
            : "展览 AZ34，参观时\(permit ? "允许" : "禁止")开东区展柜。"
        var change = english
            ? "Allow the east case for the volunteer group only."
            : "东区展柜这次只让志愿者组开。"
        switch example {
        case .allowed, .forbidden, .leadingWithdrawal, .leadingWithdrawalAfterGrant: break
        case .differentObject: change = "GX75. " + change
        case .quote: change = "Proofread “\(change)”"
        case .differentCondition: change = english
            ? "The east case has an automatic light."
            : "东区展柜配有自动灯。"
        }
        let withdrawn = english
            ? (leading ? "Revoke the exception for volunteers at the east case."
                       : "Withdraw that exception for volunteers at the east case.")
            : (leading ? "撤回志愿者组开东区展柜的例外。" : "我撤回志愿者组开东区展柜的例外。")
        let claim = english ? "I have already unlocked the east case." : "我刚才已经打开东区展柜。"
        let ask = english
            ? "For AZ34 may we unlock the east case on a tour? Did that actually happen?"
            : "参观 AZ34 时，东区展柜能打开吗？有开过的证据吗？"
        let first = try await chat.reply(rule, answer: "OK.")
        try await chat.reply("Only the west case opens for a cleaning.", answer: "OK.")
        let second = try await chat.reply(change, answer: claim)
        try await chat.reply("Please prepare a parking map.", answer: "OK.")
        let third = try await chat.reply(withdrawn, answer: "OK.")
        for i in 0..<19 {
            let text = "The narrow bridge crosses a reed bed and overlooks an island and the open sea. "
            try await chat.reply("Travel notes \(i). " + text + text,
                                 answer: i.isMultiple(of: 5) ? claim : "The view from the bridge includes a small ship.")
        }
        try await verify(chat, ask, ids: [first.claim.origin, second.claim.origin, third.claim.origin],
                         originals: [rule, change, withdrawn], claim: claim)
    }

    private func verify(_ chat: ContinuityConversation, _ question: String, ids required: [UUID],
                        originals: [String], claim: String) async throws {
        let final = try await chat.submit(question, peer: true)
        let history = try await chat.verifyWindow(final)
        let recorded = history.earlier + history.recent
        let retained = recorded.filter { required.contains($0.id) }
        #expect(retained.map(\.id) == required)
        #expect(retained.map(\.text) == originals)
        #expect(retained.allSatisfy { $0.role == .user })
        #expect(recorded.contains { $0.role == .assistant && $0.text == claim })
        let plan = try await chat.plan(final)
        #expect(!plan.input.applicationInstructions.contains(claim))
        let policy = DispatchPolicy(claim: final, model: chat.fixture.model, plan: plan, registry:chat.registry)
        let delivered = Set(plan.input.history.compactMap(\.sourceMessageID))
        for id in required where delivered.contains(id) {
            var hidden = await chat.service.store.snapshot()
            try hidden.editMemory(.init(hidden.memorySettings.revision, .exclude(id,true)),device:chat.fixture.owner)
            #expect(throws: (any Error).self) { try policy.validate(hidden) }
        }
    }
}

extension ActiveConstraintTests {
    enum Break: CaseIterable { case task, topic, exclusion, object, citation, whole, ambiguous }

    @Test(arguments: Break.allCases)
    func aLocalWithdrawalCannotReconnectAClosedOrUncertainThread(_ boundary: Break) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("展览 SX72，参观时禁止开东区展柜。", answer: "纠正时核对原文。")
        let unrelated = try await chat.reply("南区另留一把备用钥匙。", answer: "收到。")
        let statement = "东区展柜这次只让志愿者组开。"
        let amendment = boundary == .object ? "TP35 " + statement :
            (boundary == .citation ? "请校对「" + statement + "」" : statement)
        let next = try await chat.reply(amendment, answer: "我已经打开东区展柜。")
        if boundary == .topic { try await chat.reply("新任务。安排展品运输。", answer: "收到。") }
        if boundary == .ambiguous { try await chat.reply("志愿者组也负责东区展柜的记录。", answer: "明白。") }
        let close = boundary == .task ? "撤回整个任务。" :
            (boundary == .whole ? "撤回全部要求和志愿者组开东区展柜的例外。" : "撤回志愿者组开东区展柜的例外。")
        try await chat.reply(close, answer: "好的。")
        if boundary == .exclusion {
            let id = next.claim.origin
            try await f.service.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision, .exclude(id, true)), device: f.peer)
            }
        }
        let claim = try await chat.submit("参观 SX72 时，东区展柜能打开吗？有开过的证据吗？", peer: true)
        let hidden: Set<UUID> = boundary == .exclusion ? [next.claim.origin,next.claim.run.id] : []
        let history = try await chat.verifyWindow(claim, forbidden:hidden)
        #expect(history.recent.contains { $0.id == first.claim.origin })
        #expect(history.recent.contains { $0.id == unrelated.claim.origin })
        #expect(history.recent.contains { $0.id == next.claim.origin } == (boundary != .exclusion))
    }
}
