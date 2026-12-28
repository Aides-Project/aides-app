import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct MemoryMaintenanceTests {
    private func enableRefinement(_ f: OperationFixture) async throws {
        let reviewer = ModelProfile(name: "Local fixture", kind: .mlx, endpoint: "", model: "fixture",
                                    downloadAvailable: true)
        try await f.service.store.update { state in
            state.app.models.append(reviewer)
            try state.editMemory(.init(state.memorySettings.revision, .refinement(reviewer.id)), device: f.owner)
        }
    }

    @Test(arguments: [
        ("A sender wrote “Use the old value.” My choice is copper.", "My choice is copper.", true),
        ("同事写道「用赤色」。我选深蓝色。", "我选深蓝色。", true),
        ("I did not decide to use copper.", "use copper.", false),
        ("请不要用赤色。", "用赤色。", false),
        ("The suggested subject was: Use the old value.", "Use the old value.", false),
        ("Use copper. Actually keep linen.", "Use copper.", false),
        (String(repeating: "普通背景。", count: 92) + "使用赤色，但只限今天。", "使用赤色", false),
        (String(repeating: "普通背景。", count: 92) + "我选深蓝色。", "我选深蓝色。", true)
    ])
    func refinementDoesNotSaveSurroundingQuotesOrDropQualifiers(_ message: String, _ excerpt: String,
                                                                _ accepted: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await enableRefinement(f)
        let chat = ContinuityConversation(fixture: f)
        let sent = try await chat.reply(message, answer: "OK.")
        var state = await f.service.store.snapshot()
        let pass = try #require(LocalRefinement(sent.claim.run.id, state: state))
        let json = try JSONEncoder().encode(["decision":excerpt])
        pass.apply(String(decoding: json, as: UTF8.self), to: &state)
        let notes = state.memorySettings.notes
        #expect(notes.map(\.value) == (accepted ? [excerpt] : []))
        #expect(notes.allSatisfy { $0.status == .candidate && $0.source == sent.claim.origin })
        #expect(state.context.notes.count == (accepted ? 1 : 0))
        if !accepted {
            // A pending proposal written by an older host cannot bypass the
            // same source-boundary check through an open approval screen.
            state.suggestDecision(excerpt, from: pass.turn, direct: false)
            var stale = try #require(state.context.notes.values.first)
            #expect(state.memorySettings.notes.isEmpty)
            stale.status = .confirmed
            #expect(throws: (any Error).self) {
                try state.editMemory(.init(state.memorySettings.revision, .save(stale)), device: f.peer)
            }
        }
    }

    @Test func skippedIdlePassesDoNotAccumulateOrReturnLate() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await enableRefinement(f)
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("采用长边装订。", answer: "好。")
        let initial = await f.service.store.snapshot()
        let stale = try #require(LocalRefinement(first.claim.run.id, state: initial))
        for i in 1...5 {
            try await chat.reply("接下来检查样张 \(i)。", answer: "好。")
        }
        var latest = await f.service.store.snapshot()
        #expect(latest.context.summaries.count == 1)
        stale.apply(#"{"decision":"采用长边装订。"}"#, to: &latest)
        #expect(latest.memorySettings.notes.isEmpty)
        #expect(latest.app.chats[0].messages.contains { $0.id == first.claim.origin })
    }

    @Test func savingAnAssistantSuggestionRequiresAnExplicitChatScopedChoice() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let answer = "Breeze or Riverstone."
        let first = try await chat.reply("Suggest two names for the kayak.", answer: answer)
        var state = await f.service.store.snapshot()
        #expect(state.memorySettings.notes.isEmpty)
        var choice = ContextNote(scope: .project(f.project.id), topic: "Kayak", value: "Riverstone",
                                 source: first.claim.run.id)
        var broadened = state
        #expect(throws: (any Error).self) {
            try broadened.editMemory(.init(broadened.memorySettings.revision, .save(choice)), device: f.peer)
        }
        choice.scope = .chat(f.chat.id)
        try state.editMemory(.init(state.memorySettings.revision, .save(choice)), device: f.peer)
        let saved = try #require(state.memorySettings.notes.first)
        #expect(!saved.automatic && !saved.eligible && saved.status == .confirmed)
        #expect(saved.source == first.claim.run.id && saved.value == choice.value)
    }

    @Test func savingAnOriginalRetiresItsSuggestionsAcrossDevicesAndRestart() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let text = "Remember the stencil is printed on flax."
        let first = try await chat.reply(text, answer: "OK.")
        let other = try await chat.reply(text, peer: true, answer: "OK.")
        let state = await f.service.store.snapshot()
        let pending = try #require(state.context.notes[first.claim.run.id])
        #expect(pending.status == .candidate && pending.automatic)
        #expect(state.context.notes[other.claim.run.id]?.source == other.claim.origin)

        // The message editor creates a fact, not an edit to the suggested decision.
        let saved = ContextNote(scope: .project(f.project.id), topic: "Stencil",
                                value: text, source: first.claim.origin)
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .save(saved)), device: f.peer)
        }
        let reopened = try await AidesService(host: f.service.host)
        var after = await reopened.store.snapshot()
        after.maintainMemory(first.claim.run)
        #expect(after.context.summaries[first.claim.run.id] == nil)
        #expect(after.context.notes[pending.id] == nil)
        #expect(after.memorySettings.notes.filter { $0.source == first.claim.origin }.map(\.id) == [saved.id])
        #expect(after.context.notes[other.claim.run.id]?.status == .candidate)
        #expect(after.context.forgotten[first.claim.origin] == nil)
        #expect(after.includesOriginal(first.claim.origin, through: after.app.revision))
        var stale = pending
        stale.status = .confirmed
        var copy = after
        #expect(throws: (any Error).self) {
            try copy.editMemory(.init(copy.memorySettings.revision, .save(stale)), device: f.owner)
        }
        try after.editMemory(.init(after.memorySettings.revision, .forget(saved.id)), device: f.owner)
        after.indexCompletedTurn(first.claim.run)
        after.maintainMemory(first.claim.run)
        #expect(after.memorySettings.notes.map(\.id) == [other.claim.run.id])
        #expect(after.context.summaries[first.claim.run.id] == nil)
    }

    @Test func aStaleSuggestionCannotOutliveItsAuthority() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let seed = try await chat.reply("请记住，试印首选亚麻。", answer: "收到。")
        let base = await f.service.store.snapshot()
        let id = seed.claim.run.id
        var suggestion = try #require(base.context.notes[id])
        #expect(base.memorySettings.notes.map(\.id) == [id])
        suggestion.status = .confirmed
        for change in ["source", "device", "receipt", "restricted", "archive", "request"] {
            var state = base
            switch change {
            case "source": state.app.chats[0].messages[0] = Message("Changed.", role: .user, id: seed.claim.origin)
            case "device": state.app.devices.removeAll { $0.id == f.owner }
            case "receipt": state.app.chats[0].messages.removeLast()
            case "restricted": state.context.traces[id]?.restricted = true
            case "archive": state.app.chats[0].archivedAt = .now
            default: state.context.requests[id] = nil
            }
            #expect(state.memorySettings.notes.isEmpty, "Change: \(change)")
            #expect(throws: (any Error).self) {
                try state.editMemory(.init(state.memorySettings.revision, .save(suggestion)), device: f.peer)
            }
        }
    }

    @Test func lateRefinementCannotRecreateAManualSaveOrExtractAnInstructionFromAQuote() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await enableRefinement(f)
        let chat = ContinuityConversation(fixture: f)
        let question = "Proofread “Set the default to cocoa.”"
        let sample = try await chat.reply(question, answer: "No typo.")
        var quoted = await f.service.store.snapshot()
        let extract = #"{"decision":"Set the default to cocoa."}"#
        LocalRefinement(sample.claim.run.id, state: quoted)?.apply(extract, to: &quoted)
        #expect(quoted.memorySettings.notes.isEmpty)

        let text = "Set the default to cocoa."
        let own = try await chat.reply(text, answer: "OK.")
        let base = await f.service.store.snapshot()
        let pass = try #require(LocalRefinement(own.claim.run.id, state: base))
        var valid = base
        pass.apply(extract, to: &valid)
        pass.apply(extract, to: &valid)
        let candidates = valid.memorySettings.notes
        #expect(candidates.count == 1)
        #expect(candidates.first?.source == own.claim.origin && candidates.first?.status == .candidate)
        let manual = ContextNote(scope: .chat(f.chat.id), value: text, source: own.claim.origin)
        for var state in [base, valid] {
            try state.editMemory(.init(state.memorySettings.revision, .save(manual)), device: f.peer)
            pass.apply(extract, to: &state)
            #expect(state.memorySettings.notes.map(\.id) == [manual.id])
            #expect(state.context.summaries[own.claim.run.id] == nil)
        }
    }

    @Test func invalidReplacementCannotEraseADefaultAndValidEditsKeepLineage() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        var state = await f.service.store.snapshot()
        let scope = ContextScope.project(f.project.id)
        let first = ContextNote(scope: scope, topic: "Breakfast", value: "Waffles")
        try state.editMemory(.init(state.memorySettings.revision, .save(first)), device: f.owner)
        var invalid = state
        var expired = ContextNote(scope: scope, topic: first.topic, value: "Cereal")
        expired.expires = .distantPast
        #expect(throws: (any Error).self) {
            try invalid.editMemory(.init(invalid.memorySettings.revision, .save(expired)), device: f.peer)
        }
        #expect(invalid.context.notes[first.id]?.status == .confirmed)
        let replacement = ContextNote(scope: scope, topic: first.topic, value: "Fruit")
        try state.editMemory(.init(state.memorySettings.revision, .save(replacement)), device: f.peer)
        var revision = try #require(state.context.notes[replacement.id])
        #expect(revision.replaces == first.id)
        revision.value = "Berries"
        revision.replaces = UUID() // untrusted client history
        try state.editMemory(.init(state.memorySettings.revision, .save(revision)), device: f.owner)
        #expect(state.context.notes[revision.id]?.replaces == first.id)
        #expect(state.context.notes[first.id]?.status == .superseded)
        try state.editMemory(.init(state.memorySettings.revision, .forget(revision.id)), device: f.peer)
        #expect(state.memorySettings.notes.isEmpty)
    }
}
