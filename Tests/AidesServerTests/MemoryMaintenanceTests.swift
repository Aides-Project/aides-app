import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct MemoryMaintenanceTests {
    /// Seed the on-disk shape written by earlier versions. New turns must
    /// never create either a decision candidate or a staging summary.
    private static func legacy(_ task: Run, value: String, direct: Bool = true) -> ContextNote {
        var note = ContextNote(scope: .chat(task.chatID), type: .decision, value: value, source: task.inputMessageID)
        if direct { note.id = task.id }
        note.version = 1
        note.automatic = true
        note.status = .candidate
        return note
    }

    @Test(arguments: [
        ("A sender wrote “Use the old value.” My choice is copper.", "My choice is copper."),
        ("同事写道「用赤色」。我选深蓝色。", "我选深蓝色。"),
        ("I did not decide to use copper.", "use copper."),
        ("请不要用赤色。", "用赤色。"),
        ("Use copper. Actually keep linen.", "Use copper."),
        (String(repeating: "普通背景。", count: 92) + "使用赤色，但只限今天。", "使用赤色")
    ])
    func oldPartialCandidatesRequireANewManualSave(_ message: String, _ excerpt: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let sent = try await ContinuityConversation(fixture: f).reply(message, answer: "OK.")
        let base = await f.service.store.snapshot()
        #expect(base.context.notes.isEmpty && base.context.summaries.isEmpty)
        for direct in [true, false] {
            var state = base
            var stale = Self.legacy(sent.claim.run, value: excerpt, direct: direct)
            state.context.notes[stale.id] = stale
            #expect(state.memorySettings.notes.isEmpty)
            stale.status = .confirmed
            #expect(throws: (any Error).self) {
                try state.editMemory(.init(state.memorySettings.revision, .save(stale)), device: f.peer)
            }
        }
    }

    @Test func chatWordsAndLegacyRefinerPreferencesDoNotCreateMemory() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await f.service.store.update { state in
            state.refinementModelID = f.model.id
        }
        for message in ["请记住，下次采用长边装订。", "Remember our default is cocoa.",
                        "Translate “remember the previous choice”.", "以后这个项目改用亚麻。"] {
            let sent = try await chat.reply(message, answer: #"{"decision":"Store this."}"#)
            let state = await f.service.store.snapshot()
            #expect(state.context.notes.isEmpty && state.context.summaries.isEmpty)
            #expect(state.app.chats[0].messages.contains { $0.id == sent.claim.origin && $0.text == message })
        }
        let reopened = try await AidesService(host: f.service.host)
        let restored = await reopened.store.snapshot()
        #expect(restored.context.notes.isEmpty && restored.context.summaries.isEmpty)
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
        try await f.service.store.update { state in
            for task in [first.claim.run, other.claim.run] {
                state.context.notes[task.id] = Self.legacy(task, value: text)
            }
        }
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
        #expect(after.context.summaries[first.claim.run.id] == nil)
        #expect(after.context.notes[pending.id] == nil)
        #expect(after.memorySettings.notes.filter { $0.source == first.claim.origin }.map(\.id) == [saved.id])
        #expect(after.context.notes[other.claim.run.id]?.status == .candidate)
        #expect(after.context.forgotten[first.claim.origin] == nil)
        #expect(after.app.chats.contains { $0.messages.contains { $0.id == first.claim.origin } })
        var stale = pending
        stale.status = .confirmed
        var copy = after
        #expect(throws: (any Error).self) {
            try copy.editMemory(.init(copy.memorySettings.revision, .save(stale)), device: f.owner)
        }
        try after.editMemory(.init(after.memorySettings.revision, .forget(saved.id)), device: f.owner)
        #expect(after.memorySettings.notes.map(\.id) == [other.claim.run.id])
        #expect(after.context.summaries[first.claim.run.id] == nil)
    }

    @Test func aStaleSuggestionCannotOutliveItsAuthority() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let seed = try await chat.reply("请记住，试印首选亚麻。", answer: "收到。")
        var base = await f.service.store.snapshot()
        let id = seed.claim.run.id
        base.context.notes[id] = Self.legacy(seed.claim.run, value: "请记住，试印首选亚麻。")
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
