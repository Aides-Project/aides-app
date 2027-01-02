import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Build the same settings the paired client submits. None of the choices
/// are derived from the text of the draft or from its attachment names.
enum FixtureSourceChoice: CaseIterable, Sendable {
    case ordinary, messageOnly, selectedOnly

    func submission(_ text: String, state: ServerState, model: ModelProfile,
                    file: ChatFileAttachment? = nil) throws -> NewMessage {
        let route = try #require(ChatModelRoute(model, in: state.app))
        var choice = TurnSelection(revision: try #require(state.contextRevision))
        choice.modelID = route.modelID
        choice.connectionID = route.connectionID
        choice.credentialRevision = route.credentialRevision
        choice.preferenceRevision = state.app.settings.preferenceRevision
        if self == .messageOnly { choice.messageOnly = true }
        if self == .selectedOnly { choice.selectedOnly = true }
        return NewMessage(text: text, modelID: model.id, approveCloud: !model.kind.isLocal,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: file.map { [$0] },
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: self == .ordinary ? nil : choice,
            expectedRoute: route, requestID: UUID())
    }
}

struct RecallDirectionsTests {
    // Use a fresh store for each variant. Otherwise the earlier variant would
    // itself add a pair and change the very history being compared.
    @Test(arguments: [
        "What is the banner colour?",
        "Do not consult my earlier conversation. Only use this message.",
        "Use neither our past chats nor the memories saved in this project.",
        "只查前三轮。不要看助手回答。刚才的颜色是什么？",
        "Translate “Do not check the project memory.”",
        "The scope is our final two exchanges. What colour did we choose?",
        "聊天可以往回看，别把这次的回答存进项目记忆。",
        "Please consult all project facts and use their full contents."
    ], [FixtureSourceChoice.ordinary, .messageOnly])
    func admissionAndRestorationUseTheChosenSources(_ question: String, _ mode: FixtureSourceChoice) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let seed = try await chat.reply("The banner colour is silver. BANNER47", answer: "Noted. REPLY71")
        let fact = ContextNote(scope: .project(f.project.id), type: .fact, topic: "Banner colour",
                               value: "Banner colour is ZL93.")
        let rule = ContextNote(scope: .project(f.project.id), type: .instruction, value: "Use format FR27.")
        try await f.service.store.update { state in
            for item in [fact, rule] {
                try state.editMemory(.init(state.memorySettings.revision, .save(item)), device: f.owner)
            }
        }
        let draft = try mode.submission(question, state: await f.service.store.snapshot(), model: f.model)
        _ = try await f.service.message(in: f.chat.id, input: draft, deviceID: f.peer)
        let task = try #require(try await f.service.store.claimQueuedReply())
        let state = await f.service.store.snapshot()
        let plan = try await chat.plan(task)
        let policy = DispatchPolicy(claim: task, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(state)
        var restored = try AppJSON.decoder().decode(ServerState.self, from: state.workspaceSnapshot())
        try restored.restoreRows(state.workspaceRows())
        try policy.validate(restored)
        let pin = try #require(restored.context.requests[task.run.id])
        let basis = try #require(pin.basis)
        let current = try #require(restored.context.notes[rule.id])
        let ordinary = mode == .ordinary
        #expect(pin.deviceID == f.peer && pin.modelID == f.model.id)
        #expect(basis.isolated == !ordinary)
        #expect(basis.selectionPolicy == AppState.currentInputPolicy)
        var unversioned = pin
        unversioned.basis?.selectionPolicy = nil
        #expect(throws: (any Error).self) { try unversioned.validateRecall(of: question, state: restored) }
        var obsolete = pin
        obsolete.basis?.adjacentReplyDigest = "legacy-single-reply"
        #expect(throws: (any Error).self) { try obsolete.validateRecall(of: question, state: restored) }
        #expect(basis.allows(current) == ordinary)
        #expect(plan.input.currentMessage.text.utf8.elementsEqual(question.utf8))
        let ids = plan.input.history.compactMap(\.sourceMessageID)
        #expect(ids == (ordinary ? [seed.claim.origin, seed.claim.run.id] : []))
        let visible = try plan.input.reviewableText()
        for marker in ["BANNER47", "REPLY71", "FR27"] { #expect(visible.contains(marker) == ordinary) }
        // Mentioning a fact is not a read of the fact. An actual lookup
        // would have to supply evidence and a corresponding receipt.
        #expect(!visible.contains("ZL93"))
        #expect(!plan.trace.sources.contains { $0.location.id == fact.id })
        #expect(plan.trace.sources.contains { $0.location.id == rule.id } == ordinary)
        if !ordinary {
            #expect(basis.notes.isEmpty && basis.workspaceRead == nil)
            #expect(plan.trace.sources.isEmpty && plan.input.blocks.isEmpty)
        }

        // The frozen selection still depends on the exact submitted bytes.
        let row = try #require(restored.app.chats[0].messages.firstIndex { $0.id == task.origin })
        restored.app.chats[0].messages[row] = Message(question + " Added.", role: .user, id: task.origin)
        #expect(throws: (any Error).self) {
            try ChatContextPreparation.prepare(work: task.run, model: f.model, snapshot: restored)
        }
        try await chat.complete(task, plan, answer: "Done.")
        let completed = await f.service.store.snapshot()
        #expect(completed.context.traces[task.run.id]?.calls == 1)
        #expect(completed.context.notes.count == 2)
        #expect(completed.context.summaries[task.run.id] == nil)
    }

    @Test(arguments: [
        "Remember our colour is red.", "Remember our colour is red. Do not save it.",
        "记住这次的代号是山竹。", "不要保存这句话。", "Save this as a project memory."
    ])
    func chatTextCannotCreateLinkedFactsAndExistingOnesCanBeForgotten(_ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let result = try await chat.reply(text, peer: true, answer: "OK.")
        let state = await f.service.store.snapshot()
        #expect(result.plan.input.currentMessage.text == text)
        #expect(state.context.notes.isEmpty && state.context.summaries.isEmpty)
        #expect(state.context.traces[result.claim.run.id]?.calls == 1)
        let fact = ContextNote(scope: .chat(f.chat.id), value: "Selected colour WK97.", source: result.claim.origin)
        await #expect(throws: (any Error).self) {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision, .save(fact)), device: f.peer)
            }
        }
        try await f.service.store.update { state in
            try state.loadLegacyLinkedNote(fact)
            state.revise()
        }
        let saved = await f.service.store.snapshot()
        let record = try #require(saved.context.notes[fact.id])
        #expect(!record.automatic && record.status == .confirmed && record.source == result.claim.origin)
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .forget(fact.id)), device: f.owner)
        }
        let reopened = try await AidesService(host: f.service.host)
        let after = await reopened.store.snapshot()
        #expect(after.context.notes[fact.id] == nil && after.context.forgotten[result.claim.origin] == true)
        #expect(after.context.summaries[result.claim.run.id] == nil)
    }

    @Test func syntheticCapture() async throws {
        guard let file = ProcessInfo.processInfo.environment["AIDES_SYNTHETIC_CAPTURE"] else { return }
        struct Row: Decodable { let question: String }
        let data = try Data(contentsOf: URL(fileURLWithPath:file))
        let rows = try JSONDecoder().decode([Row].self,from:data)
        try #require(rows.count <= 128)
        for (i,row) in rows.enumerated() {
            let f = try await OperationFixture()
            defer { f.cleanup() }
            let chat = ContinuityConversation(fixture:f)
            let result = try await chat.reply(row.question,peer:true,answer:"Understood.")
            let state = await chat.service.store.snapshot()
            var restored = try AppJSON.decoder().decode(ServerState.self,from:state.workspaceSnapshot())
            try restored.restoreRows(state.workspaceRows())
            let prior = state.context.notes[result.claim.run.id]?.status == .candidate
            let candidate = restored.context.notes[result.claim.run.id]?.status == .candidate
            #expect(prior == candidate)
            let pin = try #require(restored.context.requests[result.claim.run.id])
            let staged = restored.context.summaries[result.claim.run.id] != nil
            #expect(!candidate && !staged)
            let restricted = restored.context.traces[result.claim.run.id]?.restricted == true
            print("capture-boundary \(i) candidate=\(candidate) staged=\(staged) restricted=\(restricted) isolated=\(pin.basis?.isolated == true)")
        }
    }

    // Optional replay with a temporary test workspace and synthetic input.
    // The harness exports only ordinal, source flags and host rejection.
    @Test func syntheticSources() async throws {
        guard let file = ProcessInfo.processInfo.environment["AIDES_SYNTHETIC_SOURCE_DIRECTIONS"] else { return }
        struct Row: Decodable { let q: String?; let ask: String? }
        let data = try Data(contentsOf: URL(fileURLWithPath:file))
        let rows = try JSONDecoder().decode([Row].self,from:data)
        try #require(rows.count <= 256)
        for (i,row) in rows.enumerated() {
            let f = try await OperationFixture()
            defer { f.cleanup() }
            let chat = ContinuityConversation(fixture:f)
            if row.ask != nil {
                try await chat.reply("The ribbon colour is in earlier message BX76.",answer:"Noted.")
            }
            let note = ContextNote(scope:.project(f.project.id), type:.fact, topic:"邀请函系带 invitation ribbon",value:"Invitation ribbon 邀请函系带 XS85")
            let rule = ContextNote(scope:.project(f.project.id), type:.instruction,value:"Use format FG15.")
            try await chat.service.store.update { state in
                for item in [note,rule] {
                    try state.editMemory(.init(state.contextRevision ?? 0, .save(item)),device:f.owner)
                }
            }
            let claim: ClaimedReply
            do { claim = try await chat.submit(row.q ?? row.ask ?? "", peer:true) }
            catch { print("source-boundary \(i) rejected"); continue }
            let state = await chat.service.store.snapshot()
            let pin = try #require(state.context.requests[claim.run.id])
            let plan = try await chat.plan(claim)
            try DispatchPolicy(claim:claim, model:f.model,plan:plan,registry:chat.registry).validate(state)
            let prompt = try plan.input.reviewableText()
            let got = prompt.contains("XS85")
            #expect(got == plan.trace.sources.contains { $0.location.id == note.id })
            print("source-boundary \(i) fact=\(got) rule=\(prompt.contains("FG15")) history=\(prompt.contains("BX76")) isolate=\(pin.basis?.isolated == true)")
        }
    }
}
