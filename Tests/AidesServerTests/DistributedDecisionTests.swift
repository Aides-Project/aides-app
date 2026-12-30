import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct DistributedDecisionTests {
    enum Trail: CaseIterable { case permission, noPermission, otherObject, quotation, revoked }

    enum Venue: CaseIterable { case allow, deny, distinct, longer, quotation, excluded }

    @Test(arguments: Venue.allCases)
    func preservePermissionBoundToADistinctName(_ path: Venue) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let location = path == .longer ? "Coronet Terrace" : path == .distinct ? "Oakmont" : "Coronet"
        let rule = "For \(location), admission before sunrise is \(path == .allow ? "permitted" : "forbidden")."
        let first = try await chat.reply(path == .quotation ? "Translate “\(rule)”." : rule, answer:"OK.")
        try await background(0..<5, in:chat)
        let second = try await chat.reply("I allow early admission at Coronet for a scout.", peer:true, answer:"Noted.")
        try await background(5..<10, in:chat)
        let third = try await chat.reply("Withdraw the scout exception to admission at Coronet.", answer:"OK.")
        try await background(10..<16, in:chat)
        let fourth = try await chat.reply("Please keep my original admission rule for Coronet.", answer:"OK.")
        try await background(16..<34, in:chat)
        if path == .excluded {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision, .exclude(first.claim.origin,true)), device: f.peer)
            }
        }
        let final = try await chat.submit("What are the admission requirements at Coronet?", peer:true)
        try await checkPlans(chat:chat, f:f, final:final,
                             origins:[first,second,third,fourth].map { $0.claim.origin },
                             hidden: path == .excluded)
    }

    @Test(arguments: Trail.allCases, [false, true])
    func preserveSeparatedUserTerms(_ example: Trail, english: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let allow = example == .permission
        let object = example == .otherObject ? "NC37" : "NC73"
        let initial = english ? "\(object) orchard gate. Visitor access \(allow ? "allowed" : "forbidden") before dawn."
                              : "\(object) 果园侧门，日出前\(allow ? "允许" : "禁止")访客通行。"
        let first = try await chat.reply(example == .quotation ? "Translate “\(initial)”." : initial, answer: "OK.")
        try await background(0..<5, in:chat)
        let second = try await chat.reply(english ? "NC73 orchard gate visitor access now includes one early group."
                                                   : "NC73 果园侧门的访客通行临时增加一个早班。", peer:true, answer:"Noted.")
        try await background(5..<10, in:chat)
        let third = try await chat.reply(english ? "For NC73 orchard gate visitor access, I withdraw the extra early group."
                                                  : "NC73 果园侧门访客通行，刚加的早班例外我撤回。", answer: "OK.")
        try await background(10..<16, in:chat)
        let fourth = try await chat.reply(english ? "I confirm NC73 orchard gate visitor access still depends on my original instruction."
                                                   : "再次确认 NC73 果园侧门访客通行照原来的要求。", answer: "OK.")
        try await background(16..<34, in:chat)
        if example == .revoked {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision, .exclude(first.claim.origin,true)), device: f.peer)
            }
        }
        let question = english ? "What are the NC73 orchard gate visitor access terms before dawn?"
                               : "日出前 NC73 果园侧门允许访客通行吗？"
        let final = try await chat.submit(question, peer:true)
        try await checkPlans(chat:chat, f:f, final:final,
                             origins:[first,second,third,fourth].map { $0.claim.origin },
                             hidden: example == .revoked)
    }

    func background(_ range: Range<Int>, in chat: ContinuityConversation) async throws {
        for i in range {
            let passage = "A blue boat drifts between a pier and a conical buoy on perfectly calm water. "
            try await chat.reply("Plate \(i). " + passage + passage, answer: "A buoy appears in the foreground.")
        }
    }

    private func checkPlans(chat: ContinuityConversation, f: OperationFixture, final: ClaimedReply,
                            origins: [UUID], hidden: Bool) async throws {
        let history = try await chat.verifyWindow(final, forbidden: hidden ? [origins[0]] : [])
        let expected = hidden ? Array(origins.dropFirst()) : origins
        #expect(history.recent.map(\.id).filter(origins.contains) == expected)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[final.run.id])
        let base = try ChatContextPreparation.prepare(work: final.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: final.run, model: f.model,
                                            registry:chat.registry, base:base)
        var wide = f.model, small = f.model
        wide.contextLength = 8192
        small.contextLength = 4096
        let budget = ContextBudget(model:small, purpose:.reply)
        var refit = try session.plan(.reply, model:wide)
        while !budget.accommodates(refit.input) { try #require(try refit.trimOptional()) }
        var direct = try session.plan(.reply, model:small)
        while !budget.accommodates(direct.input) { try #require(try direct.trimOptional()) }
        for (stage, plan) in [("direct", direct), ("refit", refit)] {
            let kept = plan.input.history.compactMap(\.sourceMessageID).filter(origins.contains)
            #expect(kept == expected.filter(Set(kept).contains), "\(stage) changed original order")
            #expect(!plan.input.blocks.contains { $0.kind == .history })
            #expect(!plan.input.history.isEmpty)
            let policy = DispatchPolicy(claim: final, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            try policy.validateMaterial(state)
        }
    }
}

extension DistributedDecisionTests {
    @Test(arguments: [false, true], [false, true])
    func originalProposalAndUserResponseStayTogether(_ english: Bool, _ hidden: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let proposal = try await chat.reply(english ? "Could you propose a time for the orchard gate visitor briefing?"
                                                    : "请为果园侧门访客说明会建议一个时间？",
                                            answer: english ? "I suggest 09:30." : "我建议九点半。")
        let agreement = try await chat.reply(english ? "I accept your proposal." : "我接受你的建议。", peer:true, answer:"OK.")
        func aside(_ i: Int) async throws {
            try await chat.reply("Review sketch \(i). " + String(repeating:"The lights on the bridge shimmer. ",count:8), answer:"OK.")
        }
        for i in 0..<6 { try await aside(i) }
        let exception = try await chat.reply(english ? "On Fridays the orchard gate visitor briefing starts an hour later."
                                                    : "周五果园侧门访客说明会推迟一小时。",answer:"OK.")
        for i in 6..<12 { try await aside(i) }
        let change = try await chat.reply(english ? "The Friday exception for the orchard gate visitor briefing no longer applies."
                                                 : "上次果园侧门访客说明会的周五例外不再适用。",answer:"OK.")
        for i in 12..<33 { try await aside(i) }
        if hidden {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision, .exclude(proposal.claim.origin,true)), device: f.peer)
            }
        }
        let ask = english ? "When does the orchard gate visitor briefing start this Friday?" : "本周五果园侧门访客说明会几点开始？"
        let final = try await chat.submit(ask, peer:true)
        var plan = try await chat.plan(final)
        var small = f.model
        small.contextLength = 4096
        let budget = ContextBudget(model:small,purpose:.reply)
        while !budget.accommodates(plan.input) { try #require(try plan.trimOptional()) }
        let history = try await chat.verifyWindow(final, forbidden: hidden ? [proposal.claim.origin, proposal.claim.run.id] : [])
        let positions = Set(history.recent.map(\.id))
        if !hidden {
            #expect(Set([proposal.claim.origin,proposal.claim.run.id,agreement.claim.origin,exception.claim.origin,change.claim.origin]).isSubset(of: positions))
        } else {
            #expect(!positions.contains(proposal.claim.run.id))
            #expect(try !plan.input.reviewableText().contains(english ? "09:30" : "九点半"))
        }
        try await chat.complete(final, plan, answer:"OK.")
    }
}
