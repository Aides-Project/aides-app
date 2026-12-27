import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct KeyedHistorySwitchTests {
    @Test(arguments: [
        ("North pier KT57.", "The permit for North pier KT57 was renewed. Use AD89.", "AD89"),
        ("North pier KT57.", "The permit for South pier KT57 was renewed. Use AD89.", "PA53"),
        ("KT57.", "An unrelated KT57 note says AD89.", "PA53")
    ])
    func subjectCanContainItsIdentifier(_ subject: String, _ change: String, _ expected: String) throws {
        var key = try #require(KeyedHistory("Return to \(subject) Which permit number applies to KT57?"))
        key.consider(Message("North pier KT57 permit number PA53.", role:.user), at:0)
        key.consider(Message("New task. \(change)", role:.user), at:2)
        #expect(key.originals.count == 1 && key.originals[0].text.contains(expected))
        key.gap(at:4)
        #expect(key.originals.isEmpty)
    }

    @Test(arguments: [
        ("New task. Is ‘Pier QT68 beacon LS72’ a complete sentence?", false),
        ("新任务。请校对这句「Pier QT68 beacon LS72」。", false),
        ("New task. Theatre QT68 beacon LS72.", false),
        ("New task. Pier QT68 now uses LS72.", true),
        ("新任务。Pier 的 QT68 改为 LS72。", true)
    ])
    func explicitReturnUsesDirectSubjectInsteadOfQuotedMatch(_ other: String, _ revised: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("Pier QT68 beacon WB13.", answer: "OK.")
        try await chat.reply(other, answer: "Noted.")
        let claim = try await chat.submit("Return to the pier. What is the QT68 beacon?", peer:true)
        var plan = try await chat.plan(claim)
        let state = await chat.service.store.snapshot()
        for length in [f.model.contextLength, 4096] {
            var model = f.model
            model.contextLength = length
            while !ContextBudget(model:model, purpose:.reply).accommodates(plan.input) {
                try #require(try plan.trimOptional())
            }
            let input = try plan.input.reviewableText()
            #expect(input.contains(revised ? "LS72" : "WB13"))
            if !revised { #expect(!input.contains("LS72")) }
            try DispatchPolicy(claim:claim, model:f.model, plan:plan, registry:chat.registry).validate(state)
        }
    }

    @Test(arguments: [false, true])
    func verifiedLaterEditSurvivesAScriptSwitchAndRefitting(_ chinese: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = chinese ? "任务 SS72 的场地是北座，门牌 DY66。" : "Order VL-54 label BV42."
        let edit = chinese ? "Move SS72 to the south building, door AP28." : "生产单 VL-54 的首件改为 TN82。"
        let query = chinese ? "SS72 当前场地的门牌呢？" : "What is the current label for VL-54?"
        let start = try await chat.reply(first, answer: "OK.")
        func advance(_ range: Range<Int>) async throws {
            for i in range {
                try await chat.reply("Progress \(i)", answer: String(repeating: "data ", count: 1030) + String(i))
            }
        }
        try await advance(0..<5)
        let changed = try await chat.reply(edit, peer: true, answer: "OK.")
        #expect(changed.plan.trace.localHistory?[start.claim.run.id] != nil)
        try await advance(5..<29)
        let claim = try await chat.submit(query)
        let state = await chat.service.store.snapshot()
        var plan = try await chat.plan(claim)
        for length in [f.model.contextLength, 4096] {
            var model = f.model
            model.contextLength = length
            while !ContextBudget(model: model, purpose: .reply).accommodates(plan.input) {
                try #require(try plan.trimOptional())
            }
            let wire = try plan.input.reviewableText()
            #expect(wire.contains(edit))
            let source = try #require(plan.trace.sources.first { $0.location.id == changed.claim.origin })
            #expect(source.kind == .history && source.location.position == "task/key")
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            for id in [start.claim.origin, changed.claim.origin] {
                var revoked = state
                try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(id, true)), device: f.peer)
                #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
            }
        }
        try await chat.complete(claim, plan)
        let final = await chat.service.store.snapshot()
        let citation = try #require(plan.trace.sources.first { $0.location.id == changed.claim.origin })
        guard case let .text(text) = try final.citation(claim.run.id, key: citation.id) else {
            Issue.record("Missing original correction")
            return
        }
        #expect(text == edit)
    }

    @Test func onlyDirectRevisionsOfTheSameIdentifierTravelWithTheAnchor() throws {
        let first = Message("Publication WQ91 cover RC18.", role: .user)
        let edit = Message("WQ91 改成 LK88。", role: .user)
        let next = Message("WQ91 更正为 XF62。", role: .user)
        let ask = "What is the current cover for publication WQ91?"
        var key = try #require(KeyedHistory(ask))
        for (i, line) in [first, edit, next].enumerated() { key.consider(line, at: i * 2) }
        for (i, text) in ["Translate “WQ91 改成 VD32。”", "假设 WQ91 改成 HQ45。",
                          "WQ91 改成 CP92 吗？", "Quote: move WQ91 to room AG88."].enumerated() {
            key.consider(Message(text, role: .user), at: 6 + i * 2)
        }
        #expect(key.originals.map(\.id) == [first.id, edit.id, next.id])
        let latest = Message("WQ91 换成青色。", role: .user)
        key.consider(latest, at: 14)
        #expect(key.originals.map(\.id) == [first.id, next.id, latest.id])
        for text in ["WQ91 的负责人是 RA19。", "Move the shipment WQ91 to bay KM12.",
                     "Change WQ91 delivery time to RM28.", "另一个编号 WQ910 改为 HQ17。",
                     "摘录：WQ91 改成深蓝色。", "WQ91 不动，其他物件换成红色。"] {
            var one = try #require(KeyedHistory(ask))
            one.consider(first, at: 0)
            one.consider(Message(text, role: .user), at: 2)
            #expect(one.originals.map(\.id) == [first.id])
        }
        #expect(KeyedHistory("What was the original cover for publication WQ91?") == nil)
        #expect(KeyedHistory("WQ91 最初的封面是什么？") == nil)
        let other = Message("New task. Inventory WQ91 shelf XZ37.", role: .user)
        key.consider(other, at: 16)
        #expect(key.originals.map(\.id) == [other.id])
        key.gap(at: 18)
        #expect(key.originals.isEmpty)
    }
}
