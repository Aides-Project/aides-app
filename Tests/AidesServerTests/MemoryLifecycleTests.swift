import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct MemoryLifecycleTests {
    @Test func forgettingANoteKeepsChatTextButLosingTheOriginalInvalidatesThePlan() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let original = try await chat.reply("Remember the signs: P05 and A16.", answer: "A16 is second.")
        let user = original.claim.origin
        let note = ContextNote(scope: .chat(f.chat.id), value: "A separately saved fact.", source: user)
        try await f.service.store.update { state in
            try state.loadLegacyLinkedNote(note)
        }
        let pending = try await chat.submit("按第二个。", peer: true)
        let plan = try await chat.plan(pending)
        #expect(plan.input.history.contains { $0.sourceMessageID == user })
        let policy = DispatchPolicy(claim: pending, model: f.model, plan: plan, registry: chat.registry)
        let before = await f.service.store.snapshot()
        // Removing a memory withdraws its own value, not the underlying chat.
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .forget(note.id)), device: f.owner)
        }
        let state = await f.service.store.snapshot()
        #expect(before.context.notes[note.id]?.value == note.value)
        #expect(state.context.notes[note.id] == nil)
        #expect(state.context.summaries[original.claim.run.id] == nil)
        let saved = try state.workspaceRows()
        var restored = try AppJSON.decoder().decode(ServerState.self, from: state.workspaceSnapshot())
        try restored.restoreRows(saved)
        try policy.validate(restored)
        let retained = try ChatContextPreparation.prepare(work: pending.run, model: f.model, snapshot: restored)
        #expect(retained.history.compactMap(\.sourceMessageID) == [user, original.claim.run.id])
        #expect(try !retained.reviewableText().contains(note.value))
        let index = try #require(restored.app.chats.firstIndex { $0.id == f.chat.id })
        restored.app.chats[index].messages.removeAll { $0.id == user || $0.id == original.claim.run.id }
        #expect(throws: (any Error).self) { try policy.validate(restored) }
        #expect(try ChatContextPreparation.prepare(work: pending.run, model: f.model, snapshot: restored).history.isEmpty)
        #expect(!MemoryWorkspaceAdapter.canReference(user, currentChat: f.chat.id, device: f.peer, in: restored))

        try await chat.complete(pending, plan, answer: "A16.")
        var selection = TurnSelection(revision: await f.service.store.snapshot().contextRevision ?? 0)
        selection.reference = user
        selection.modelID = f.model.id
        let selected = try await chat.reply("使用选中的原话。", peer: true, selection: selection, answer: "OK.")
        // The selected message is already in recent history. Include it once.
        #expect(selected.plan.input.history.filter { $0.sourceMessageID == user }.map(\.text)
                == ["Remember the signs: P05 and A16."])
        #expect(!selected.plan.input.blocks.contains { $0.kind == .reference || $0.kind == .memory })
        let next = try await chat.reply("继续。")
        let ids = next.plan.input.history.compactMap(\.sourceMessageID)
        #expect(ids.contains(user) && ids.contains(original.claim.run.id))
        #expect(ids.contains(selected.claim.origin) && ids.contains(selected.claim.run.id))
        #expect(!next.plan.input.blocks.contains { $0.kind == .reference || $0.kind == .memory })
        #expect(try !next.plan.input.reviewableText().contains(note.value))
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
    func savedRepliesAndMemoryCitationsHaveSeparateLifetimes(_ sourced: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let seed = try await chat.reply("Start a discussion.", answer: "OK.")
        let note = ContextNote(scope: .chat(f.chat.id), type: .fact, topic: "Harbor",
                               value: "Harbor samples are printed on linen.", source: sourced ? seed.claim.origin : nil)
        try await f.service.store.update { state in
            if sourced { try state.loadLegacyLinkedNote(note) }
            else { try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner) }
        }
        let menu = try await chat.reply("Harbor samples", answer: "A. S28. B. C93.")
        #expect(!menu.plan.trace.sources.contains { $0.kind == .memory })
        // Reopen a completion from a host that injected a fact. The citation
        // still needs its original source. The saved answer is ordinary text.
        try await f.service.store.update { state in
            let task = menu.claim.run.id
            let saved = try #require(state.context.notes[note.id])
            var trace = try #require(state.context.traces[task])
            trace.restricted = true
            trace.sources = [.init(id:"R1",kind:.memory,location:.init(saved.id,version:saved.version),label:"Harbor")]
            state.context.traces[task] = trace
        }
        let follow = try await chat.reply("按第二个。", peer: true, answer: "C93.")
        #expect(follow.plan.input.history.contains { $0.sourceMessageID == menu.claim.run.id })
        #expect(!follow.plan.input.blocks.contains { $0.kind == .memory })
        let claim = try await chat.submit("继续。")
        let plan = try await chat.plan(claim)
        let state = await f.service.store.snapshot()
        #expect(MemoryWorkspaceAdapter.canReference(menu.claim.run.id, currentChat: f.chat.id,
                                                    device: f.peer, in: state))
        #expect(!MemoryWorkspaceAdapter.canReference(menu.claim.run.id, currentChat: UUID(),
                                                     device: f.peer, in: state))
        let shown = try OperationGateway(registry: chat.registry).trace(menu.claim.run.id, device: f.peer, in: state)
        #expect(shown.sources.contains { $0.location.id == note.id })
        let reader = OperationGateway(registry: chat.registry)
        #expect(try reader.citation(menu.claim.run.id, key: "R1", device: f.peer, in: state) == note.value)
        let expected = [seed, menu, follow].flatMap { [$0.claim.origin, $0.claim.run.id] }
        #expect(plan.input.history.compactMap(\.sourceMessageID) == expected)
        #expect(try !plan.input.reviewableText().contains(note.value))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(state)

        func checkText(_ old: ServerState) throws {
            try policy.validate(old)
            let rebuilt = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: old)
            #expect(rebuilt.history.compactMap(\.sourceMessageID) == expected)
            #expect(rebuilt.history.map(\.text).suffix(4) == ["Harbor samples", "A. S28. B. C93.", "按第二个。", "C93."])
            #expect(!rebuilt.blocks.contains { $0.kind == .memory })
            let doc = try old.currentChatDocument(chatID: f.chat.id, device: f.peer)
            #expect(doc.entries.map(\.text) == rebuilt.history.map(\.text))
        }
        for id in [seed.claim.run.id, menu.claim.run.id, follow.claim.run.id] {
            var old = state
            old.context.requests[id]?.basis?.selectionPolicy = nil
            try checkText(old)
        }
        let saved = try #require(state.context.notes[note.id])
        for action in ["edit","forget","expire","recreate","revoke","source","automatic","scope","lostSource"] {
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
            case "source": old.context.notes[note.id]?.source = sourced ? nil : seed.claim.origin
            case "automatic": old.context.notes[note.id]?.automatic = true
            case "lostSource": old.context.traces[menu.claim.run.id]?.sources.removeAll()
            default: old.context.notes[note.id]?.scope = .global
            }
            #expect(throws: (any Error).self) { try old.citation(menu.claim.run.id, key: "R1") }
            if action == "revoke" {
                #expect(throws: (any Error).self) { try policy.validate(old) }
                #expect(throws: (any Error).self) { try old.currentChatDocument(chatID: f.chat.id, device: f.owner) }
                let paired = try old.currentChatDocument(chatID: f.chat.id, device: f.peer)
                #expect(paired.entries.map(\.text) == plan.input.history.map(\.text))
            } else {
                try checkText(old)
            }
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
