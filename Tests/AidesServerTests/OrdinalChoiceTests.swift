import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct OrdinalChoiceTests {
    @Test(arguments: ["第一种。", "后一个", "Second!", "The first one.", "I’ll go with option two.",
                      "“第二个”", "第二个？", "第二个问题还没处理。", "The first one might work.",
                      "If I go with option two.", "She said “Second.”", "Not the first one."])
    func aReferenceDoesNotTurnAnAssistantProposalIntoAnAction(_ response: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let old = try await chat.reply("给两款封套。", answer: "第一款 Q3V，第二款 D6B。")
        let menu = try await chat.reply("换一组纸质封套。", answer: "First: linen H8P. Second: vellum S4L.")
        let pick = try await chat.reply(response, answer: "OK.")
        let follow = try await chat.submit("继续。", peer: true)
        let history = try await chat.verifyWindow(follow)
        #expect(history.recent.map(\.id) == [old.claim.origin, old.claim.run.id, menu.claim.origin, menu.claim.run.id,
                                            pick.claim.origin, pick.claim.run.id])
        #expect(history.recent[4].text == response)
        let state = await chat.service.store.snapshot()
        #expect(state.context.notes.isEmpty)
    }

    @Test(arguments: [false, true])
    func aMenuCannotCrossAnAttachmentOrAnExplicitExclusion(_ once: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let menu = try await chat.reply("Give me two routes.",
            file: once ? .init(name: "once.txt", text: "Private material.") : nil,
            answer: "First A6V, second E4G.")
        if !once {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision, .exclude(menu.claim.origin,true)), device: f.peer)
            }
        }
        let pending = try await chat.submit("I choose the second one.")
        let view = try await chat.verifyWindow(pending, forbidden: [menu.claim.origin,menu.claim.run.id])
        #expect(view.recent.isEmpty && view.earlier.isEmpty)
        #expect(view.planningTurns.isEmpty)
    }
}
