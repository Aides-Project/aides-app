import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct TranscriptContentTests {
    @Test func nineLabelsAndTheirVerbatimCompilationAreOrdinaryText() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let chat = ContinuityConversation(fixture: fixture)
        var originals = [UUID]()
        var labels = [String]()
        for n in 1...9 {
            let label = "Orbit-\(n)AA"
            let turn = try await chat.reply("Record \(label).", answer: "Saved.")
            originals.append(turn.claim.origin)
            labels.append(label)
        }
        let quote = try await chat.reply("Collect all labels.", answer: labels.joined(separator: " "))
        let state = await fixture.service.store.snapshot()
        let current = try state.currentChatDocument(chatID: fixture.chat.id, device: fixture.peer)
        #expect(current.entries.count == 20)
        #expect(current.entries.last?.text == labels.joined(separator: " "))
        // Every distinct exchange survives without extra copy links.
        let next = try await chat.reply("Repeat the list.")
        let identities = next.plan.input.history.compactMap(\.sourceMessageID)
        #expect(identities.contains(quote.claim.run.id))
        #expect(Set(originals).isSubset(of: identities))
    }

    @Test func oneTurnFileAndIndependentlyConfirmedNote() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let file = ChatFileAttachment(name: "proof.txt", text: "The canal map wash is RH41, from batch DG32.")
        let source = try await chat.reply("Which wash is listed in the attachment?", file: file, answer: "The proof uses RH41.")
        try #require(source.plan.trace.restricted && !source.plan.input.attachments.isEmpty)
        try #require(try source.plan.input.reviewableText().contains("DG32"))
        let next = try await chat.reply("What is the canal map wash?", peer: true, answer: "Please supply the source.")
        let before = try next.plan.input.reviewableText()
        #expect(before.contains("RH41") && !before.contains("DG32"))
        let note = ContextNote(scope: .project(f.project.id), topic: "Canal map wash",
                               value: "The canal map wash is RH41. Independent copy BL78.")
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.peer)
        }
        let ordinary = try await chat.reply("What is the canal map wash?", answer: "Please select a source.")
        #expect(ordinary.plan.trace.sources.isEmpty)
        #expect(try !ordinary.plan.input.reviewableText().contains("BL78"))

        // Only the explicit local proposal supplies search text. It can
        // read the independent note, never the file behind the old turn.
        var selection = TurnSelection(revision: await f.service.store.snapshot().contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.lookup = true
        let claim = try await chat.submit("What is the canal map wash?", selection: selection)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                            registry: chat.registry, base: base)
        let menu = try session.plan(.lookup, model: f.model)
        #expect(try menu.input.reviewableText().contains("search_memory"))
        let read = #"{"requests":[{"op":"search_memory","query":"canal map wash"}]}"#
        let result = try await session.evaluate(read, latest: fixedState(state))
        try #require(result.gained && result.verified == 1)
        let plan = try session.plan(.reply, model: f.model)
        let citation = try #require(plan.trace.sources.first { $0.kind == .memory && $0.location.id == note.id })
        let after = try plan.input.reviewableText()
        #expect(after.contains("RH41") && after.contains("BL78") && !after.contains("DG32"))
        #expect(plan.input.attachments.isEmpty && plan.verifiedIDs == [note.id])
        #expect(plan.input.history.contains { $0.sourceMessageID == source.claim.run.id })
        try await chat.complete(claim, plan, answer: "Received.")
        let reopened = try await AidesService(host: f.service.host)
        let saved = await reopened.store.snapshot()
        guard case let .text(text) = try saved.citation(claim.run.id, key: citation.id) else {
            Issue.record("Expected the independent note")
            return
        }
        #expect(text == note.value)
        try await reopened.store.update {
            try $0.editMemory(.init($0.contextRevision ?? 0, .forget(note.id)), device: f.peer)
        }
        let retired = await reopened.store.snapshot()
        #expect(throws: (any Error).self) { try retired.citation(claim.run.id, key: citation.id) }
    }
}
