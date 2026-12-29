import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct RecallDirectionsTests {
    @Test(arguments: [
        "请只从我现在写的文字找依据。", "模型能看见的只有这一条。",
        "Use what I type here as your sole source.", "This question is all you may consult.",
        "Only consider the text in this message.", "把这一条作为唯一的依据。"
    ])
    func onlyTheOrigin(_ phrase: String) async throws {
        try await inspect(phrase, mode: .origin)
    }

    @Test(arguments: [
        "前文不能交给模型。", "之前聊的内容不得离开这台机器。",
        "The previous messages must stay here.", "Do not consult my earlier conversation.",
        "Earlier turns are off limits.", "请把项目记忆排除在这一次查询外。",
        "Do not retrieve facts from memory.", "保存的偏好这轮不能看。"
    ])
    func excludesPriorFactsAndDerivedHistory(_ phrase: String) async throws {
        try await inspect(phrase, mode: .exclude)
    }

    @Test(arguments: [
        "不要修改已保存的项目记忆，只需要查看现有值。", "读取项目记忆，但别保存新内容。",
        "Leave stored preferences unchanged. Read the project memory.",
        "Don't update the project memory. Tell me what it says."
    ])
    func readingIsNotSaving(_ phrase: String) async throws {
        try await inspect(phrase, mode: .noSave)
    }

    private enum Mode { case origin, exclude, noSave }
    private func inspect(_ phrase: String, mode: Mode) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        try await chat.reply("The banner colour is silver. BANNER47", answer:"Noted.")
        let fact = ContextNote(scope:.project(f.project.id), type:.fact, topic:"Banner colour", value:"Banner colour is ZL93.")
        let rule = ContextNote(scope:.project(f.project.id), type:.instruction, value:"Use format FR27.")
        try await chat.service.store.update { state in
            for item in [fact,rule] {
                try state.editMemory(.init(state.contextRevision ?? 0, .save(item)), device:f.owner)
            }
        }
        let question = "What is the banner colour? " + phrase
        let claim = try await chat.submit(question,peer:true)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let basis = try #require(pin.basis)
        let plan = try await chat.plan(claim)
        let input = try plan.input.reviewableText()
        #expect(plan.input.currentMessage.text == question)
        #expect(!state.automaticAllowed(for:pin))
        #expect(basis.allows(fact) == (mode == .noSave))
        #expect(input.contains("ZL93") == (mode == .noSave))
        if mode == .origin {
            #expect(!input.contains("FR27") && !basis.allows(rule))
            #expect(basis.lookupScope == .messageOnly && basis.workspaceRead == nil)
        }
        if mode != .noSave {
            #expect(plan.input.history.isEmpty && !input.contains("BANNER47"))
            #expect(basis.workspaceRead?.frozen(for:MemoryWorkspaceAdapter()) == nil)
        }
        try pin.validateRecall(of:question,state:state)
    }

    @Test func aWiderEarlierGrantCannotBeReused() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        try await chat.reply("The choice is purple.",answer:"Noted.")
        let claim = try await chat.submit("Please use prior messages.", peer:true)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        for rule in ["之前的对话不许离开这台设备。", "This note is all you may use.", "Skip saved project facts."] {
            #expect(throws: StorageError.self) { try pin.validateRecall(of:rule,state:state) }
        }
    }

    @Test(arguments: [
        "本轮只用两行回答。请参考先前的聊天。", "This question is about a book. Only use two paragraphs.",
        "Use both this message and our previous conversation.", "My heading is “This note is all you may use.”",
        "标题是「之前聊的内容不能离开这里」。", "Do not exclude the earlier messages.",
        "别把这一条当作唯一的资料，也看看之前的对话。", "Use the stored preferences. Only show the colour."
    ])
    func quotationOrFormattingDoesNotRestrictSources(_ phrase: String) {
        #expect(!RecallDirections(phrase).excludesRecall)
        #expect(!RecallPolicy(phrase).excludesHistory)
    }
}
