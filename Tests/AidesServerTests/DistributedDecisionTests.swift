import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct DistributedDecisionTests {
    enum Trail: CaseIterable { case permission, noPermission, otherObject, quotation, revoked }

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
        func background(_ range: Range<Int>) async throws {
            for i in range {
                let passage = "A blue boat drifts between a pier and a conical buoy on perfectly calm water. "
                try await chat.reply("Plate \(i). " + passage + passage, answer: "A buoy appears in the foreground.")
            }
        }
        try await background(0..<5)
        let second = try await chat.reply(english ? "NC73 orchard gate visitor access now includes one early group."
                                                   : "NC73 果园侧门的访客通行临时增加一个早班。", peer:true, answer:"Noted.")
        try await background(5..<10)
        let third = try await chat.reply(english ? "For NC73 orchard gate visitor access, I withdraw the extra early group."
                                                  : "NC73 果园侧门访客通行，刚加的早班例外我撤回。", answer: "OK.")
        try await background(10..<16)
        let fourth = try await chat.reply(english ? "I confirm NC73 orchard gate visitor access still depends on my original instruction."
                                                   : "再次确认 NC73 果园侧门访客通行照原来的要求。", answer: "OK.")
        try await background(16..<34)
        if example == .revoked {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision, .exclude(first.claim.origin,true)), device: f.peer)
            }
        }
        let question = english ? "What are the NC73 orchard gate visitor access terms before dawn?"
                               : "日出前 NC73 果园侧门允许访客通行吗？"
        let final = try await chat.submit(question, peer:true)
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
            let origins = [first, second, third, fourth].map { $0.claim.origin }
            let kept = plan.input.history.compactMap(\.sourceMessageID).filter(origins.contains)
            if example == .permission || example == .noPermission {
                #expect(kept == origins, "\(stage) retained \(origins.indices.filter { kept.contains(origins[$0]) })")
            } else { #expect(!kept.contains(first.claim.origin)) }
            let policy = DispatchPolicy(claim: final, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            try policy.validateMaterial(state)
        }
    }
}
