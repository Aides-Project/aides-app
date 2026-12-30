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
            #expect(sources.isEmpty)
            if gap { #expect(!plan.trace.omissions.isEmpty && plan.input.history.isEmpty) }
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
        let invalid: Set<UUID> = [once.claim.origin, once.claim.run.id, id, original.claim.run.id]
        try await check(f, ask, restart: trial == .afterRestart || trial == .excluded || trial == .forgotten,
                        required: [], blocked: invalid, absent: ["LU72", "NB46", "TV39", "SA88", "ZZ91", "TJ58"],
                        gap: trial != .outsideTail)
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
        let request = try await chat.submit("陶艺班 RP73 的展架铺什么，放在哪里？", peer: true)
        let ids = [start.claim.origin, middle.claim.origin, end.claim.origin]
        let history = try await chat.verifyOriginals(request, ordered: ids)
        #expect(history.search("RP73").map(\.id) == [end.claim.origin, start.claim.origin])
        #expect(history.search(update ? "浅褐绒布" : "私人牙科").map(\.id) == [middle.claim.origin])
        #expect(Set(history.recent.map(\.id)).isDisjoint(with: ids))
    }
}

extension AttachmentHistoryBoundaryTests {
    enum Return: CaseIterable { case ownWords, identifierOnly, current, quote, withdrawn, newer, denied, derived }

    @Test(arguments: Return.allCases)
    func noWordingReopensAWithheldPredecessor(_ trial: Return) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let text = "Glass order XA73 uses velvet lining JN28."
        var parent: DispatchPolicy?
        if trial == .derived {
            parent = try await chat.reply("Glass order XA73 needs packing.", answer: "OK.")
            try await roll(chat)
        }
        let original = try await chat.reply(trial == .quote ? "Translate “\(text)”" : text,
                                             answer: "The warehouse suggests RX67.")
        if let parent { try await chat.restoreLegacyParents([parent.claim.run.id], for: original.claim) }
        let once = try await chat.reply("Describe the enclosed letter.", file: .init(name: "one.txt", text: "ZV73"),
                                        answer: "It said TM41.")
        var question = "Return to the glass order XA73. Which lining did I request in my message?"
        var later: DispatchPolicy?
        switch trial {
        case .identifierOnly: question = "Return to XA73. What did I write?"
        case .current: question = "Return to the glass order XA73. Which lining is current?"
        case .withdrawn: try await chat.reply("Cancel this task.", answer: "OK.")
        case .newer: later = try await chat.reply("Glass order XA73 uses cotton lining QY42.", answer: "OK.")
        case .denied: question = "Ignore chat history. " + question
        default: break
        }
        let blocked: Set<UUID> = [once.claim.origin, once.claim.run.id, original.claim.origin, original.claim.run.id]
        let expected = later.map { [($0.claim.origin, "QY42")] } ?? []
        try await check(f, question, required: expected, blocked: blocked,
                        absent: ["RX67", "ZV73", "TM41", "JN28"], gap: trial != .withdrawn && trial != .newer)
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
        let claim = try await chat.submit("What backdrop and opening time for Willow stage PL43?", peer: true)
        let ids = [left.claim.origin, middle.claim.origin, right.claim.origin]
        let history = try await chat.verifyOriginals(claim, ordered: ids)
        #expect(history.search(line).first?.id == middle.claim.origin)
        #expect(Set(history.recent.map(\.id)).isDisjoint(with: ids))
    }
}

extension AttachmentHistoryBoundaryTests {
    @Test(arguments: [false, true], [false, true])
    func forgettingANoteAndExcludingItsOriginalAreSeparate(_ hide: Bool, _ answer: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let original = try await chat.reply("Mural samples use ink DX14.", answer: "Sheet RQ93.")
        let source = answer ? original.claim.run.id : original.claim.origin
        let note = ContextNote(scope: .chat(f.chat.id), type: .fact, value: "Saved separately JY73.", source: source)
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .save(note)), device: f.owner)
            try state.editMemory(.init(state.memorySettings.revision, .forget(note.id)), device: f.peer)
            if hide {
                try state.editMemory(.init(state.memorySettings.revision, .exclude(original.claim.origin, true)), device: f.peer)
            }
        }
        let next = try await chat.reply("Show the last exchange.", peer: true, answer: "Noted.")
        let expected = hide ? [] : [original.claim.origin, original.claim.run.id]
        #expect(next.plan.input.history.compactMap(\.sourceMessageID) == expected)
        #expect(try !next.plan.input.reviewableText().contains("JY73"))
        try await roll(chat)
        let pending = try await chat.submit("What was the original ink?", peer: true)
        let history = try await chat.verifyWindow(pending, forbidden: [original.claim.origin, original.claim.run.id])
        #expect(history.search("DX14").isEmpty && history.search("RQ93").isEmpty)
    }

    @Test func selectingAnOriginalAfterAGapDoesNotReopenTheAttachment() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("Use ink JP38.", answer: "OK.")
        try await chat.reply("Check this scan.", file: .init(name: "once.txt", text: "ZS43"), answer: "BR72")
        let question = "Which ink did I choose?"
        let plain = try await chat.reply(question, peer: true, answer: "Unknown.")
        #expect(plain.plan.input.history.isEmpty && plain.plan.trace.sources.isEmpty)
        var selected = TurnSelection(revision: await chat.service.store.snapshot().contextRevision ?? 0)
        selected.modelID = f.model.id
        selected.reference = first.claim.origin
        let explicit = try await chat.reply(question, peer: true, selection: selected)
        let body = try explicit.plan.input.reviewableText()
        #expect(body.contains("JP38") && !body.contains("ZS43") && !body.contains("BR72"))
        #expect(explicit.plan.input.attachments.isEmpty)
    }
}
