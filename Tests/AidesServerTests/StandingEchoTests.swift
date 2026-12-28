import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct StandingEchoTests {
    @Test(arguments: ["RZ875", "青禾", "Ivy"], [false, true])
    func aDirectRepeatCannotOutliveItsSource(_ value: String, standing: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let rule = ContextNote(scope: .project(f.project.id), type: .instruction, value: "Prefer plain text.")
        if standing {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision, .save(rule)), device: f.owner)
            }
        }
        let original = try await chat.reply("本期封面的署名是\(value)。", answer: "了解。")
        let copied = try await chat.reply(value == "Ivy" ? "Repeat." : "复述。", peer: true, answer: value)
        try #require(copied.plan.input.history.contains {
            $0.sourceMessageID == original.claim.origin && $0.text.contains(value)
        })
        #expect((copied.plan.trace.localReplayRevision != nil) == standing)
        #expect(copied.plan.input.blocks.contains { $0.kind == .instruction && $0.text == rule.value } == standing)
        let independent = try await chat.reply("The printer is in room DD51.", answer: "Room DD51 confirmed.")
        try #require(independent.plan.input.history.contains {
            $0.sourceMessageID == copied.claim.run.id && $0.text == value
        })
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .exclude(original.claim.origin, true)), device: f.peer)
        }
        let current = try await chat.reply("封面的署名是什么？", answer: "请重新提供。")
        let input = try current.plan.input.reviewableText()
        #expect(!input.contains(value))
        #expect(input.contains("DD51"))
        #expect(current.plan.input.blocks.contains { $0.kind == .instruction && $0.text == rule.value } == standing)
        let state = await f.service.store.snapshot()
        #expect(state.memorySettings.excluded == [original.claim.origin])
    }

    @Test(arguments: ["同名", "ordinary", "quoted"])
    func aShortWordAloneIsNotAnAttribution(_ mode: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let source = try await chat.reply("The reading room is Ivy. 门口写着青禾。", answer: "OK")
        let next: DispatchPolicy
        switch mode {
        case "同名":
            next = try await chat.reply("另一个项目由青禾负责。只回复姓名。", answer: "青禾")
        case "ordinary":
            next = try await chat.reply("Is it fine to wait here?", answer: "OK")
        default:
            next = try await chat.reply("Does the phrase “Repeat Ivy” sound natural?", answer: "Ivy")
        }
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .exclude(source.claim.origin, true)), device: f.peer)
        }
        let check = try await chat.reply("Tell me more.", answer: "OK.")
        let ids = Set(check.plan.input.history.compactMap(\.sourceMessageID))
        #expect(ids.contains(next.claim.origin) && ids.contains(next.claim.run.id))
        #expect(!ids.contains(source.claim.origin) && !ids.contains(source.claim.run.id))
    }

    @Test(arguments: [false, true])
    func aShortAnswerToTheSameFieldNeedsTheVisibleStatement(_ chinese: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let value = chinese ? "南溪" : "Eli"
        let statement = chinese ? "投影厅的值班人是南溪。" : "The projection hall attendant is Eli."
        let question = chinese ? "投影厅的值班人是谁？" : "Who is the projection hall attendant?"
        let original = try await chat.reply(statement, answer: "Noted.")
        let copy = try await chat.reply(question, peer: true, answer: value)
        try #require(copy.plan.input.history.contains { $0.sourceMessageID == original.claim.origin })
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .exclude(original.claim.origin, true)), device: f.peer)
        }
        // Check the history projection itself, before a possible gap can
        // suppress the reply in a continuation.
        let next = try await chat.submit("What was the first exchange?")
        let snapshot = await f.service.store.snapshot()
        let input = try ChatContextPreparation.prepare(work: next.run, model: f.model, snapshot: snapshot)
        #expect(!input.history.contains { $0.sourceMessageID == copy.claim.run.id })
    }
    // The same short value may be the answer with or without a field
    // label. Neither the source nor the reply has to end at the value.
    @Test(arguments: [
        ["记住署名是夏荷。请暂时不印刷。", "请复述。", "夏荷"],
        ["The dispatch alias is Zoë. No deliveries today.", "Repeat.", "The alias is Zoë."],
        ["前台的代称为南窗，夜间不用。", "前台的代称是什么？只给名称。", "南窗。"],
        ["The new driver is Mae, for this week.", "Who is the new driver?", "Mae"],
        ["展览代称是桥北。", "复述。", "这次展览的代称是桥北。"],
        ["Please remember the workshop alias is Pia.", "Please repeat that.", "Pia."],
    ])
    func copiedFieldIsBoundToTheFittedStatement(_ sample: [String]) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply(sample[0], answer: "Noted.")
        let second = try await chat.reply(sample[1], peer: true, answer: sample[2])
        try #require(second.plan.input.history.contains { $0.sourceMessageID == first.claim.origin })
        let before = await f.service.store.snapshot()
        #expect(before.context.requests[second.claim.run.id]?.echoOrigins == [first.claim.run.id])
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .exclude(first.claim.origin, true)), device: f.peer)
        }
        let next = try await chat.submit("Tell me about our earlier conversation.")
        let after = await f.service.store.snapshot()
        let input = try ChatContextPreparation.prepare(work: next.run, model: f.model, snapshot: after)
        #expect(!input.history.contains { $0.sourceMessageID == second.claim.run.id })
    }
}
