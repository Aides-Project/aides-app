import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct AttachmentHistoryBoundaryTests {
    private func roll(_ chat: ContinuityConversation) async throws {
        for i in 1...6 {
            try await chat.reply("Outdoor sketch \(i)", answer: String(repeating: "Sun and shade. ", count: 350))
        }
    }

    /// Inspect the final roles or cited originals, including a retry after the
    /// normal plan has already been built. The other device asks the question.
    private func check(_ f: OperationFixture, _ question: String, restart: Bool = false,
                       required: [(UUID, String)], blocked: Set<UUID>, absent: [String],
                       gap: Bool = false) async throws {
        let server = restart ? try await AidesService(host: f.service.host) : f.service
        let input = NewMessage(text: question, modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await server.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await server.store.claimQueuedReply())
        let state = await server.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let registry = ComponentRegistry(workspace: server.host.directory)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                            model: f.model, registry: registry, base: base)
        var small = f.model
        small.contextLength = 4096
        let normal = try session.plan(.reply, model: f.model)
        let narrow = try session.plan(.reply, model: small)
        var retry = normal
        while !ContextBudget(model: small, purpose: .reply).accommodates(retry.input) {
            try #require(try retry.trimOptional())
        }
        for (stage, plan) in [("normal", normal), ("4096", narrow), ("refit", retry)] {
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: registry)
            try policy.validate(state)
            let text = try plan.input.reviewableText()
            let sources = plan.trace.sources.filter { $0.kind == .history }
            #expect(plan.input.attachments.isEmpty && plan.dependencies.lookup.isEmpty && plan.trace.calls == 1)
            #expect(blocked.isDisjoint(with: plan.input.history.compactMap(\.sourceMessageID)))
            #expect(blocked.isDisjoint(with: sources.map(\.location.id)))
            for id in blocked { #expect(plan.trace.localHistory?[id] == nil) }
            for marker in absent { #expect(!text.contains(marker), "\(stage) leaked \(marker)") }
            if gap { #expect(plan.input.applicationInstructions.contains("unavailable") && !plan.trace.omissions.isEmpty) }
            for (id, marker) in required {
                let line = plan.input.history.contains { $0.sourceMessageID == id && $0.role == .user && $0.text.contains(marker) }
                let key = sources.first { $0.location.id == id && $0.label.contains("user") }?.id
                let excerpt = plan.input.blocks.contains { $0.kind == .history && $0.citation == key && $0.text.contains(marker) }
                #expect(line || excerpt, "\(stage) missing user evidence \(marker)")
                if line || excerpt {
                    var revoked = state
                    try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(id, true)), device: f.owner)
                    #expect(throws: (any Error).self) { try policy.validate(revoked) }
                }
            }
        }
    }

    enum Request: CaseIterable { case ordinary, named, afterRestart, outsideTail, first, pronoun, excluded, forgotten }

    @Test(arguments: Request.allCases)
    func independentOriginalIsNotAnAnswerAboutTheAttachment(_ trial: Request) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let original = try await chat.reply("笛套 KJ82 的内衬用松烟色，代号 TJ58。", answer: "收到。")
        let id = original.claim.origin
        let named = "回到笛套 KJ82。我的留言里指定的内衬代号是什么？"
        if trial == .ordinary {
            try await check(f, named, required: [(id, "TJ58")], blocked: [], absent: [])
            return
        }
        let once = try await chat.reply("只在本轮读这张排练厅便签 LU72，列出两个地点。",
            file: .init(name: "hall.txt", text: "Room NB46 or TV39. Index SA88."), answer: "一是 NB46，二是 TV39。")
        try #require(once.plan.trace.restricted && once.plan.trace.localHistory == nil)
        if trial == .excluded || trial == .forgotten {
            try await f.service.store.update { state in
                if trial == .excluded {
                    try state.editMemory(.init(state.contextRevision ?? 0, .exclude(id, true)), device: f.owner)
                } else {
                    // Forget the linked fact. This does not erase the visible
                    // transcript or test a manual selection of its original.
                    let note = ContextNote(scope: .chat(f.chat.id), value: "笛套 KJ82，ZZ91。", source: id)
                    try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
                    try state.editMemory(.init(state.contextRevision ?? 0, .forget(note.id)), device: f.owner)
                }
            }
        }
        if trial == .outsideTail { try await roll(chat) }
        let ask = trial == .pronoun ? "刚才那份里的第二个地点呢？" :
            (trial == .first ? "回看最初的笛套 KJ82 留言，内衬代号是什么？" : named)
        let denied = trial == .excluded || trial == .forgotten || trial == .pronoun
        var invalid: Set<UUID> = [once.claim.origin, once.claim.run.id]
        if denied { invalid.formUnion([id, original.claim.run.id]) }
        try await check(f, ask, restart: trial == .afterRestart || denied,
            required: denied ? [] : [(id, "TJ58")], blocked: invalid,
            absent: ["LU72", "NB46", "TV39", "SA88", "ZZ91"] + (denied ? ["TJ58"] : []), gap: trial == .pronoun)
    }

    @Test(arguments: [true, false])
    func shortChangeBetweenTwoIndependentlyNamedFacts(_ update: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let start = try await chat.reply("陶艺班 RP73 的展架上铺灰麻布。", answer: "好。")
        let middle = try await chat.reply(update ? "不对，换成浅褐绒布。" : "我约了私人牙科检查。", answer: "好。")
        let end = try await chat.reply("陶艺班 RP73 的展架靠着西侧门。", answer: "好的。")
        try await roll(chat)
        var required = [(start.claim.origin, "灰麻布"), (end.claim.origin, "西侧门")]
        if update { required.append((middle.claim.origin, "浅褐绒布")) }
        try await check(f, "陶艺班 RP73 的展架铺什么，放在哪里？", required: required,
            blocked: update ? [] : [middle.claim.origin, middle.claim.run.id], absent: ["私人牙科"])
    }
}

extension AttachmentHistoryBoundaryTests {
    enum Return: CaseIterable { case ownWords, identifierOnly, current, quote, withdrawn, newer, denied, derived }

    @Test(arguments: Return.allCases)
    func onlyOneDirectlyAttributedStatementCanCrossTheFile(_ trial: Return) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let text = "Glass order XA73 uses velvet lining JN28."
        if trial == .derived {
            try await chat.reply("Glass order XA73 needs packing.", answer: "OK.")
            try await roll(chat)
        }
        let original = try await chat.reply(trial == .quote ? "Translate “\(text)”" : text,
                                             answer: "The warehouse suggests RX67.")
        if trial == .derived { try #require(original.plan.trace.localHistory != nil) }
        let once = try await chat.reply("Describe the enclosed letter.", file: .init(name: "one.txt", text: "ZV73"),
                                        answer: "It said TM41.")
        var question = "Return to the glass order XA73. Which lining did I request in my message?"
        switch trial {
        case .identifierOnly: question = "Return to XA73. What did I write?"
        case .current: question = "Return to the glass order XA73. Which lining is current?"
        case .withdrawn: try await chat.reply("Cancel this task.", answer: "OK.")
        case .newer: try await chat.reply("Glass order XA73 uses cotton lining QY42.", answer: "OK.")
        case .denied: question = "Ignore chat history. " + question
        default: break
        }
        let allowed = trial == .ownWords
        // A user's original is bound to its pair's revision by the reply
        // ID. Keep that dependency while excluding the reply text itself.
        var blocked = Set([once.claim.origin, once.claim.run.id])
        if !allowed { blocked.formUnion([original.claim.origin, original.claim.run.id]) }
        try await check(f, question, required: allowed ? [(original.claim.origin, "JN28")] : [], blocked: blocked,
                        absent: ["RX67", "ZV73", "TM41"] + (allowed ? [] : ["JN28"]), gap: allowed)
    }

    @Test(arguments: ["No, change it to linen.", "Translate “No, change it to linen.”", "If approved, change it to linen.",
                      "No, change it to linen for XP99."])
    func anInterveningLineCanHaveADifferentPurpose(_ line: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let left = try await chat.reply("Willow stage PL43 uses a canvas backdrop.", answer: "OK.")
        let middle = try await chat.reply(line, answer: "OK.")
        let right = try await chat.reply("Willow stage PL43 opens at dusk.", answer: "OK.")
        try await roll(chat)
        let direct = line == "No, change it to linen."
        var required = [(left.claim.origin, "canvas"), (right.claim.origin, "dusk")]
        if direct { required.append((middle.claim.origin, "linen")) }
        try await check(f, "What backdrop and opening time for Willow stage PL43?", required: required,
                        blocked: direct ? [] : [middle.claim.origin, middle.claim.run.id], absent: direct ? [] : ["linen"])
    }
}
