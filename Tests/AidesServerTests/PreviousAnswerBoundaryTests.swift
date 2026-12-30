import AidesCore
import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import struct Vapor.Abort

/// Exercise the ordinary local, paired admission path without a v13 grant.
/// An unresolved single-answer scope must never silently become the normal tail.
struct PreviousAnswerBoundaryTests {
    enum Variation: CaseIterable, Sendable { case single, earlier, excluded, forgotten }

    @Test(arguments: Variation.allCases, [false,true])
    func anUnresolvedPreviousAnswerCannotFallBackToEarlierPairs(_ variation: Variation, english: Bool) async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let chat = ContinuityConversation(fixture: fixture)
        if variation != .single {
            _ = try await chat.reply("Other name XY319.", answer: "Unrelated answer BV227.")
        }
        let prior = try await chat.reply(english ? "Suggest a name for the mural." : "给徒步队起个代号。",
                                         answer: english ? "Zia." : "我建议叫澄江。")
        if variation == .excluded || variation == .forgotten {
            try await chat.service.store.update { state in
                let revision = state.memorySettings.revision
                if variation == .excluded {
                    try state.editMemory(.init(revision, .exclude(prior.claim.origin, true)), device: fixture.owner)
                } else {
                    let note = ContextNote(scope: .chat(fixture.chat.id), value: "Fixture name.",
                                           source: prior.claim.run.id)
                    try state.editMemory(.init(revision, .save(note)), device: fixture.owner)
                    try state.editMemory(.init(state.memorySettings.revision, .forget(note.id)), device: fixture.owner)
                    try #require(state.context.notes[note.id] == nil)
                    try #require(state.context.forgotten[prior.claim.origin] == true)
                }
            }
        }
        let ask = english ? "Just the name from your previous answer." : "只要你上轮给的代号。"
        let before = await chat.service.store.snapshot()
        #expect(RecallDirections(ask).dialogueRange == .needsReview)
        do {
            _ = try await chat.submit(ask, peer: true)
            Issue.record("Unresolved range was accepted")
        } catch let error as Abort {
            #expect(error.status == .badRequest)
            #expect(error.reason == "Review the exact turns to use, or use only this message.")
        }
        let after = await chat.service.store.snapshot()
        #expect(before.app.chats.first?.messages == after.app.chats.first?.messages)
        #expect(before.runs.map(\.id) == after.runs.map(\.id))
    }
}
