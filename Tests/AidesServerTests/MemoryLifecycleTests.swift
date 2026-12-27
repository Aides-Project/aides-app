import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct MemoryLifecycleTests {
    @Test func longRequestKeepsTheExceptionAndNeverConfirmsIt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let text = "请记住，" + String(repeating: "草稿内容。", count: 90) + "但最终以 B25 为准。"
        let first = try await chat.reply(text, answer: "OK.")
        let long = try await chat.reply("Remember " + String(repeating: "sample ", count: 330) + "except Q72.", answer: "OK.")
        for i in 1...8 { try await chat.reply("普通对话 \(i)", answer: "OK.") }
        let state = await f.service.store.snapshot()
        let suggestion = try #require(state.context.notes[first.claim.run.id])
        #expect(suggestion.status == .candidate && suggestion.source == first.claim.origin)
        #expect(suggestion.value == text)
        #expect(state.context.notes[long.claim.run.id] == nil)
        #expect(!state.context.notes.values.contains { $0.automatic && $0.type == .goal })
        #expect(!state.context.summaries.values.contains { $0.excerpt.contains("普通对话") })
        #expect(state.memorySettings.notes.map(\.id) == [suggestion.id])
    }

    @Test(arguments: [true, false])
    func reusableLocalFactRechecksTheActualRevisionAcrossDescendants(_ sourced: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let seed = try await chat.reply("Start a discussion.", answer: "OK.")
        let note = ContextNote(scope: .chat(f.chat.id), type: .fact, topic: "Harbor",
                               value: "Harbor samples are printed on linen.", source: sourced ? seed.claim.origin : nil)
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
        }
        let menu = try await chat.reply("Harbor samples", answer: "A. S28. B. C93.")
        #expect(menu.plan.trace.sources.contains { $0.kind == .memory && $0.location.id == note.id })
        #expect(menu.plan.trace.restricted)
        let follow = try await chat.reply("按第二个。", peer: true, answer: "C93.")
        #expect(follow.plan.input.history.contains { $0.sourceMessageID == menu.claim.run.id } == !sourced)
        #expect(!follow.plan.input.blocks.contains { $0.kind == .memory })
        let claim = try await chat.submit("继续。")
        let plan = try await chat.plan(claim)
        let state = await f.service.store.snapshot()
        #expect(!MemoryWorkspaceAdapter.canReference(menu.claim.run.id, in: state))
        guard !sourced else { return }
        #expect(follow.plan.trace.localHistory?[menu.claim.run.id] != nil)
        #expect(plan.input.history.contains { $0.sourceMessageID == follow.claim.run.id })
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(state)
        let saved = try #require(state.context.notes[note.id])
        for action in ["edit","forget","expire","recreate","revoke","source","automatic","scope"] {
            var old = state
            switch action {
            case "edit":
                var change = saved
                change.value = "Harbor samples are cotton."
                try old.editMemory(.init(old.contextRevision ?? 0,.save(change)), device: f.peer)
            case "forget": try old.editMemory(.init(old.contextRevision ?? 0,.forget(note.id)), device: f.peer)
            case "expire": old.context.notes[note.id]?.expires = .distantPast
            case "recreate": old.context.notes[note.id]?.generation = UUID()
            case "revoke": old.app.devices.removeAll { $0.id == f.owner }
            case "source": old.context.notes[note.id]?.source = seed.claim.origin
            case "automatic": old.context.notes[note.id]?.automatic = true
            default: old.context.notes[note.id]?.scope = .global
            }
            #expect(throws: (any Error).self) { try policy.validate(old) }
            #expect(throws: (any Error).self) { try old.citation(menu.claim.run.id, key: "R1") }
            if action == "revoke" { continue }
            let rebuilt = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: old)
            #expect(!rebuilt.history.contains { $0.text.contains("C93") })
        }
    }

    @Test func legacyGoalCannotEnterWorkspaceOrFrozenCatalog() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let id = UUID()
        try await f.service.store.update { state in
            var legacy = ContextNote(scope: .chat(f.chat.id), type: .goal, topic: "latest", value: "Kestrel Z72")
            legacy.id = id
            legacy.automatic = true
            state.context.notes[id] = legacy
            state.revise()
        }
        let claim = try await chat.submit("Kestrel")
        let state = await f.service.store.snapshot()
        let request = try #require(state.context.requests[claim.run.id])
        let access = try TurnAccess(request, state: state, registry: chat.registry, local: true)
        #expect(request.basis?.notes[id.uuidString] == nil)
        #expect(!access.catalog.notes.contains { $0.id == id })
        #expect(try MemoryWorkspaceAdapter().freeze(in: state)["note/\(id)"] == nil)
    }
}
