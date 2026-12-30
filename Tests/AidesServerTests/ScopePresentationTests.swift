import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// The browser lists permitted options. A receipt lists only retained,
/// still readable sources for a particular answer, even on a second device.
struct ScopePresentationTests {
    @Test func pickerAndReplyDistinguishLikeNamedOwnersAndDropWithdrawnVersions() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let conversation = ContinuityConversation(fixture: f)
        let gateway = OperationGateway(registry: conversation.registry)
        let draft = OptionsRequest(f.chat)
        let area = try #require(f.chat.areaID)
        let broad = ContextNote(scope: .area(area), type: .instruction, value: "Write concise paragraphs.")
        let local = ContextNote(scope: .project(f.project.id), type: .instruction, value: "Keep the captions.")
        let fact = ContextNote(scope: .global, topic: "Mulberry", value: "Mulberry is printed on linen.")
        let other = ContextNote(scope: .chat(f.chat.id), topic: "Piano", value: "Piano rental covers tuning.")
        try await f.service.store.update { state in
            for note in [broad, local, fact, other] {
                try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
            }
        }
        let snapshot = await f.service.store.snapshot()
        let catalog = try gateway.options(draft, device: f.peer, in: snapshot)
        let options = catalog.options()
        for note in [broad, local, fact, other] {
            let offered = try #require(options.first { $0.id == note.id })
            #expect(offered.displayScope == note.scope && offered.version == 1)
            #expect(offered.preview.isEmpty && !offered.eligible)
            let text = try gateway.preview(draft, target: note.id, revision: String(catalog.scope.revision),
                                           device: f.peer, in: snapshot)
            #expect(text == note.value)
        }
        // Previewing the picker grants no discovery rights to a new message.
        let question = "What is Mulberry printed on?"
        let ordinary = try await conversation.reply(question, answer: "Please choose a source.")
        let before = try ordinary.plan.input.reviewableText()
        #expect(before.contains(local.value) && before.contains(broad.value))
        #expect(!before.contains(fact.value) && !before.contains(other.value))
        #expect(!ordinary.plan.trace.sources.contains { $0.kind == .memory })

        // Only the authorized lookup and its explicit query select the fact.
        let current = await f.service.store.snapshot()
        var choice = TurnSelection(revision: current.contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.lookup = true
        let claim = try await conversation.submit(question, selection: choice)
        let task = claim.run.id
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[task])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                            registry: conversation.registry, base: base)
        let menu = try session.plan(.lookup, model: f.model).input.reviewableText()
        #expect(menu.contains("search_memory(query)") && !menu.contains(fact.value) && !menu.contains(other.value))
        let proposal = #"{"requests":[{"op":"search_memory","query":"Mulberry"}]}"#
        let result = try await session.evaluate(proposal, latest: fixedState(state))
        try #require(result.gained && result.verified == 1)
        let plan = try session.plan(.reply, model: f.model)
        #expect(plan.verifiedIDs == [fact.id])
        let sent = try plan.input.reviewableText()
        #expect(sent.contains(local.value) && sent.contains(broad.value))
        #expect(sent.contains(fact.value) && !sent.contains(other.value))
        #expect(!sent.contains(area.uuidString) && !sent.contains(f.project.id.uuidString))
        try await conversation.complete(claim, plan)
        let completed = await f.service.store.snapshot()
        func reply(in state: ServerState) throws -> ChatCitationTrace {
            let trace = try gateway.trace(task, device: f.peer, in: state)
            return state.citationTrace(trace, task: task, device: f.peer)
        }
        let shown = try reply(in: completed)
        for note in [broad, local, fact] {
            let source = try #require(shown.trace.sources.first { $0.location.id == note.id })
            #expect(shown.displayScopes?[source.id] == note.scope)
            let originalText = try gateway.citation(task, key: source.id, device: f.peer, in: completed)
            #expect(originalText == note.value)
        }
        #expect(!shown.trace.sources.contains { $0.location.id == other.id })
        #expect(try !String(decoding: AppJSON.encoder().encode(shown), as: UTF8.self).contains(local.value))
        let original = try #require(shown.trace.sources.first { $0.location.id == local.id })
        var newer = completed
        var changed = try #require(newer.context.notes[local.id])
        changed.value = "Use short labels."
        try newer.editMemory(.init(newer.contextRevision ?? 0, .save(changed)), device: f.peer)
        let after = try reply(in: newer)
        #expect(!after.trace.sources.contains { $0.id == original.id })
        #expect(after.displayScopes?[original.id] == nil)
        #expect(after.trace.sources.contains { $0.location.id == broad.id })
        #expect(throws: (any Error).self) {
            try gateway.preview(draft, target: local.id, revision: String(catalog.scope.revision),
                                device: f.owner, in: newer)
        }
        #expect(throws: (any Error).self) {
            try gateway.citation(task, key: original.id, device: f.owner, in: newer)
        }
    }
}
