import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct MemoryLifecycleTests {
    @Test func exclusionIsSeparateFromForgetAndCannotExpandAPendingRequest() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let original = try await chat.reply("Remember the signs: P05 and A16.", answer: "A16 is second.")
        let user = original.claim.origin
        let note = ContextNote(scope: .chat(f.chat.id), value: "A separately saved fact.", source: user)
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
        }
        let pending = try await chat.submit("按第二个。", peer: true)
        let plan = try await chat.plan(pending)
        #expect(plan.input.history.contains { $0.sourceMessageID == user })
        let policy = DispatchPolicy(claim: pending, model: f.model, plan: plan, registry: chat.registry)
        let before = await f.service.store.snapshot()
        var state = before
        try state.editMemory(.init(state.contextRevision ?? 0, .exclude(user,true)), device: f.owner)
        #expect(state.context.notes[note.id]?.value == note.value)
        #expect(state.context.notes[original.claim.run.id] == nil && state.context.summaries[original.claim.run.id] == nil)
        #expect(state.memorySettings.excluded == [user])
        #expect(MemoryWorkspaceAdapter.canReference(user, in: state))
        #expect(throws: (any Error).self) { try policy.validate(state) }
        let hidden = try ChatContextPreparation.prepare(work: pending.run, model: f.model, snapshot: state)
        #expect(hidden.history.isEmpty)
        let saved = try state.workspaceRows()
        var restored = try AppJSON.decoder().decode(ServerState.self, from: state.workspaceSnapshot())
        try restored.restoreRows(saved)
        #expect(restored.memorySettings.excluded == [user])
        try restored.editMemory(.init(restored.contextRevision ?? 0, .exclude(user,false)), device: f.peer)
        #expect(restored.memorySettings.excluded == [])
        #expect(throws: (any Error).self) { try policy.validate(restored) }
        #expect(try ChatContextPreparation.prepare(work: pending.run, model: f.model, snapshot: restored).history.isEmpty)
        try await f.service.store.update { current in
            try current.editMemory(.init(current.contextRevision ?? 0, .exclude(user,true)), device: f.owner)
        }
        let replacement = try await chat.plan(pending)
        #expect(replacement.input.history.isEmpty && replacement.trace.localHistory == nil)
        try await chat.complete(pending, replacement, answer: "请重新选择。")
        var selection = TurnSelection(revision: await f.service.store.snapshot().contextRevision ?? 0)
        selection.reference = user
        selection.modelID = f.model.id
        let selected = try await chat.reply("使用选中的原话。", peer: true, selection: selection, answer: "OK.")
        #expect(selected.plan.input.blocks.contains { $0.kind == .reference && $0.text.contains("P05") })
        #expect(selected.plan.trace.restricted && selected.plan.trace.localMemory == nil)
        let next = try await chat.reply("继续。")
        #expect(!next.plan.input.history.contains { $0.sourceMessageID == user || $0.sourceMessageID == selected.claim.run.id })
    }

    @Test func separateScopesAndOneTurnOverrideRemainIndependent() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let area = try #require(f.chat.areaID)
        let rule = ContextNote(scope: .area(area), type: .instruction, value: "Default to English.")
        let fact = ContextNote(scope: .chat(f.chat.id), topic: "paper", value: "Blue paper")
        let separate = ContextNote(scope: .area(area), topic: "paper", value: "Local paper")
        let unlabelled = [ContextNote(scope: .area(area), value: "A"), ContextNote(scope: .area(area), value: "B")]
        try await f.service.store.update { state in
            for row in [rule, fact, separate] + unlabelled {
                try state.editMemory(.init(state.contextRevision ?? 0, .save(row)), device: f.owner)
            }
        }
        let single = try await chat.reply("这封改中文。", answer: "收到。")
        let again = try await chat.reply("Draft my next letter.", peer: true, answer: "OK.")
        for sent in [single,again] {
            #expect(sent.plan.input.blocks.contains { $0.kind == .instruction && $0.text == rule.value })
        }
        #expect(single.plan.input.currentMessage.text == "这封改中文。")
        #expect(again.plan.input.currentMessage.text == "Draft my next letter.")
        var state = await f.service.store.snapshot()
        let newer = ContextNote(scope: fact.scope, topic: "paper", value: "Green paper")
        try state.editMemory(.init(state.contextRevision ?? 0, .save(newer)), device: f.peer)
        #expect(state.context.notes[fact.id]?.status == .superseded)
        #expect(state.context.notes[separate.id]?.status == .confirmed)
        #expect(unlabelled.allSatisfy { state.context.notes[$0.id]?.status == .confirmed })
        #expect(!state.memorySettings.notes.contains { $0.id == fact.id })
    }
    @Test func longRequestKeepsTheExceptionAndNeverConfirmsIt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let text = "请记住，" + String(repeating: "草稿内容。", count: 90) + "但最终以 B25 为准。"
        let first = try await chat.reply(text, answer: "OK.")
        let long = try await chat.reply("Remember " + String(repeating: "sample ", count: 330) + "except Q72.", answer: "OK.")
        for i in 1...8 { try await chat.reply("普通对话 \(i)", answer: "OK.") }
        var state = await f.service.store.snapshot()
        #expect(state.context.notes.isEmpty && state.context.summaries.isEmpty)
        var suggestion = ContextNote(scope:.chat(f.chat.id),type:.decision,value:text,source:first.claim.origin)
        suggestion.id = first.claim.run.id
        suggestion.version = 1
        suggestion.status = .candidate
        suggestion.automatic = true
        state.context.notes[suggestion.id] = suggestion
        #expect(state.context.notes[long.claim.run.id] == nil)
        #expect(!state.context.notes.values.contains { $0.automatic && $0.type == .goal })
        #expect(!state.context.summaries.values.contains { $0.excerpt.contains("普通对话") })
        #expect(state.memorySettings.notes.map(\.id) == [suggestion.id])
        var legacy = state
        var preview = suggestion
        preview.value = String(text.prefix(320))
        legacy.context.notes[preview.id] = preview
        #expect(!legacy.memorySettings.notes.contains { $0.id == preview.id })
        preview.status = .confirmed
        #expect(throws: (any Error).self) {
            try legacy.editMemory(.init(legacy.contextRevision ?? 0, .save(preview)), device: f.owner)
        }
        var expired = state
        expired.context.notes[suggestion.id]?.expires = .distantPast
        var proposal = suggestion
        proposal.status = .confirmed
        #expect(throws: (any Error).self) {
            try expired.editMemory(.init(expired.contextRevision ?? 0, .save(proposal)), device: f.owner)
        }
    }

    @Test(arguments: ["本项目的纸张代号是什么？","What is the project paper code?","按第二项继续。","Choose the second paper code."])
    func onlyALiteralSearchReturnsTheUpdatedFact(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let note = ContextNote(scope:.chat(f.chat.id),type:.fact,topic:"Paper code",value:"本项目的纸张代号 paper code HY14")
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
        }
        let old = try await chat.reply("What is the project paper code?", answer:"Please select a source.")
        #expect(!old.plan.trace.sources.contains { $0.kind == .memory })
        try await f.service.store.update { state in
            var updated = try #require(state.context.notes[note.id])
            updated.value = "本项目的纸张代号 paper code WX18"
            try state.editMemory(.init(state.contextRevision ?? 0, .save(updated)),device:f.peer)
        }
        let next = try await chat.reply(question)
        let text = try next.plan.input.reviewableText()
        #expect(!text.contains("HY14") && !text.contains("WX18"))
        #expect(next.plan.input.history.contains { $0.sourceMessageID == old.claim.run.id })
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[next.claim.run.id])
        let rows = NoteSource(notes: Array(state.context.notes.values), query: "Paper code",
                              cutoff: pin.cutoff, excluded: [])
        let result = try rows.items(in: pin.scope,purpose:.reply,budget:1024)
        #expect(result.map(\.source.id) == [note.id])
        #expect(result.first?.text.contains("WX18") == true)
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
        #expect(!menu.plan.trace.sources.contains { $0.kind == .memory })
        // Reopen a completion from a host that injected an eligible fact.
        // Its pre-existing restriction must continue to bind all descendants.
        try await f.service.store.update { state in
            let task = menu.claim.run.id
            let saved = try #require(state.context.notes[note.id])
            let pin = try #require(state.context.requests[task])
            var trace = try #require(state.context.traces[task])
            trace.restricted = true
            trace.localReplayRevision = pin.scope.revision
            trace.localMemory = [saved.id]
            trace.sources = [.init(id:"R1",kind:.memory,location:.init(saved.id,version:saved.version),label:"Harbor")]
            state.context.traces[task] = trace
        }
        let follow = try await chat.reply("按第二个。", peer: true, answer: "C93.")
        #expect(follow.plan.input.history.contains { $0.sourceMessageID == menu.claim.run.id } == !sourced)
        #expect(!follow.plan.input.blocks.contains { $0.kind == .memory })
        let claim = try await chat.submit("继续。")
        let plan = try await chat.plan(claim)
        let state = await f.service.store.snapshot()
        #expect(!MemoryWorkspaceAdapter.canReference(menu.claim.run.id, in: state))
        guard !sourced else { return }
        let shown = try OperationGateway(registry: chat.registry).trace(menu.claim.run.id, device: f.peer, in: state)
        #expect(shown.localMemory == nil && shown.localHistory == nil)
        #expect(shown.sources.contains { $0.location.id == note.id })
        #expect(follow.plan.trace.localHistory?[menu.claim.run.id] != nil)
        #expect(plan.input.history.contains { $0.sourceMessageID == follow.claim.run.id })
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(state)
        // Old completed rows remain locally visible. A pre-policy fact or
        // its derived follow-up cannot authorize a fresh automatic replay.
        let markers = [menu.claim.run.id, follow.claim.run.id]
        let blocked = Set([menu.claim.origin, menu.claim.run.id, follow.claim.origin, follow.claim.run.id])
        for id in markers {
            var old = state
            old.context.requests[id]?.basis?.selectionPolicy = nil
            let original = try #require(old.app.chats.first { $0.id == f.chat.id })
            #expect(blocked.isSubset(of: original.messages.map(\.id)))
            #expect(throws: (any Error).self) { try policy.validate(old) }
            let rebuilt = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: old)
            #expect(blocked.isDisjoint(with: rebuilt.history.compactMap(\.sourceMessageID)))
            #expect(!rebuilt.blocks.contains { $0.kind == .memory })
            let pool = ChatHistory(old, chat: original, before: original.messages.count - 1,
                                   work: claim.run, local: true)
            #expect(pool.search("C93").isEmpty)
        }
        var ordinary = state
        ordinary.context.requests[seed.claim.run.id]?.basis?.selectionPolicy = nil
        let ordinaryInput = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: ordinary)
        #expect(ordinaryInput.history.contains { $0.sourceMessageID == seed.claim.run.id })
        let saved = try #require(state.context.notes[note.id])
        for action in ["edit","forget","expire","recreate","revoke","source","automatic","scope","lostMarker","lostSource"] {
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
            case "lostMarker": old.context.traces[menu.claim.run.id]?.localMemory = nil
            case "lostSource": old.context.traces[menu.claim.run.id]?.sources.removeAll()
            default: old.context.notes[note.id]?.scope = .global
            }
            #expect(throws: (any Error).self) { try policy.validate(old) }
            if action != "lostMarker" {
                #expect(throws: (any Error).self) { try old.citation(menu.claim.run.id, key: "R1") }
            }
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
