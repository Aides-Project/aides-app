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

    /// Check the retained text separately from the part fitted for this request.
    /// The attachment itself has no authorization in the new request.
    private func check(_ f: OperationFixture, _ question: String, restart: Bool = false,
                       saved: [ClaimedReply], deleted: [UUID] = [], absent: [String],
                       earlier: Bool = false) async throws {
        let server = restart ? try await AidesService(host: f.service.host) : f.service
        let input = NewMessage(text: question, modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await server.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await server.store.claimQueuedReply())
        let state = await server.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let room = try #require(state.app.chats.first { $0.id == claim.chatID })
        let index = try #require(room.messages.firstIndex { $0.id == claim.origin })
        let turns = state.savedChatTurns(in: room, device: f.peer, through: pin.historyEnd, before: index)
        let expected = saved.flatMap { [$0.origin, $0.run.id] }
        let removed = Set(deleted)
        let selected = turns.flatMap { [$0.user, $0.reply] }
        #expect(selected.map(\.id).filter(expected.contains) == expected)
        #expect(removed.isDisjoint(with: selected.map(\.id)))
        #expect(selected.allSatisfy { $0.attachments == nil && $0.presentation == nil })
        let document = try state.currentChatDocument(chatID: room.id, device: f.peer)
        #expect(document.entries.map(\.text) == selected.map(\.text))
        for marker in absent {
            #expect(!document.entries.contains { $0.text.contains(marker) })
        }
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let registry = ComponentRegistry(workspace: server.host.directory)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                            model: f.model, registry: registry, base: base)
        var large = f.model
        large.contextLength = 32768
        var standard = f.model
        standard.contextLength = 16384
        var small = f.model
        small.contextLength = 4096
        let normal = try session.plan(.reply, model: f.model)
        let narrow = try session.plan(.reply, model: small)
        var retry = normal
        while !ContextBudget(model: small, purpose: .reply).accommodates(retry.input) {
            try #require(try retry.trimOptional())
        }
        let plans = [("normal", normal), ("32768", try session.plan(.reply, model: large)),
                     ("16384", try session.plan(.reply, model: standard)), ("4096", narrow), ("refit", retry)]
        for (stage, plan) in plans {
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: registry)
            try policy.validate(state)
            let text = try plan.input.reviewableText()
            let sources = plan.trace.sources.filter { $0.kind == .history }
            #expect(plan.input.attachments.isEmpty && plan.dependencies.lookup.isEmpty && plan.trace.calls == 1)
            let ids = plan.input.history.compactMap(\.sourceMessageID)
            #expect(removed.isDisjoint(with: ids))
            #expect(removed.isDisjoint(with: sources.map(\.location.id)))
            for marker in absent { #expect(!text.contains(marker), "\(stage) leaked \(marker)") }
            #expect(sources.isEmpty)
            #expect(ids.filter(expected.contains) == (earlier ? [] : expected))
            for line in plan.input.history {
                let original = try #require(room.messages.first { $0.id == line.sourceMessageID })
                #expect(line.text.utf8.elementsEqual(original.text.utf8))
                #expect((line.role == .user) == (original.role == .user))
            }
            for exchange in saved where ids.contains(exchange.origin) {
                var revoked = state
                let index = try #require(revoked.app.chats.firstIndex { $0.id == room.id })
                revoked.app.chats[index].messages.removeAll { $0.id == exchange.origin || $0.id == exchange.run.id }
                #expect(throws: (any Error).self) { try policy.validate(revoked) }
            }
        }
    }

    enum Request: CaseIterable { case ordinary, named, afterRestart, outsideTail, first, pronoun, deleted, forgotten }

    @Test(arguments: Request.allCases)
    func independentOriginalIsNotAnAnswerAboutTheAttachment(_ trial: Request) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let question = "笛套 KJ82 的内衬用松烟色，代号 TJ58。"
        let named = "回到笛套 KJ82。我的留言里指定的内衬代号是什么？"
        if trial == .deleted {
            // The run ledger is append-only. Use an imported pair that has
            // no run, prove both messages are visible, then remove the pair.
            let imported = [Message(question, role: .user), Message("收到。", role: .assistant)]
            try await f.service.store.update { state in
                let index = try #require(state.app.chats.firstIndex { $0.id == f.chat.id })
                state.app.chats[index].messages += imported
                state.revise()
            }
            let once = try await chat.reply("只在本轮读这张排练厅便签 LU72，列出两个地点。",
                file: .init(name: "hall.txt", text: "Room NB46 or TV39. Index SA88."), answer: "一是 NB46，二是 TV39。")
            try #require(once.plan.input.history.compactMap(\.sourceMessageID) == imported.map(\.id))
            try await f.service.store.update { state in
                let index = try #require(state.app.chats.firstIndex { $0.id == f.chat.id })
                state.app.chats[index].messages.removeAll { imported.map(\.id).contains($0.id) }
                state.revise()
            }
            try await check(f, named, restart: true, saved: [once.claim], deleted: imported.map(\.id),
                            absent: ["hall.txt", "SA88", "TJ58"])
            return
        }
        let original = try await chat.reply(question, answer: "收到。")
        let id = original.claim.origin
        if trial == .ordinary {
            try await check(f, named, saved: [original.claim], absent: [])
            return
        }
        let once = try await chat.reply("只在本轮读这张排练厅便签 LU72，列出两个地点。",
            file: .init(name: "hall.txt", text: "Room NB46 or TV39. Index SA88."), answer: "一是 NB46，二是 TV39。")
        try #require(once.plan.input.attachments.first?.text?.contains("SA88") == true)
        if trial == .forgotten {
            try await f.service.store.update { state in
                let note = ContextNote(scope: .chat(f.chat.id), value: "笛套 KJ82，ZZ91。", source: id)
                try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
                try state.editMemory(.init(state.contextRevision ?? 0, .forget(note.id)), device: f.owner)
            }
        }
        if trial == .outsideTail { try await roll(chat) }
        let ask = trial == .pronoun ? "刚才那份里的第二个地点呢？" :
            (trial == .first ? "回看最初的笛套 KJ82 留言，内衬代号是什么？" : named)
        try await check(f, ask, restart: trial == .afterRestart || trial == .forgotten,
                        saved: [original.claim, once.claim], absent: ["hall.txt", "SA88", "ZZ91"],
                        earlier: trial == .outsideTail)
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
    func questionWordingDoesNotFilterSavedTextOrReopenFiles(_ trial: Return) async throws {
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
        if let parent {
            // A legacy child could carry a parent proof. Decode the old
            // shape; neither the proof nor its absence changes the transcript.
            try await f.service.store.update { state in
                let id = original.claim.run.id
                let trace = try #require(state.context.traces[id])
                let row = try AppJSON.encoder().encode(trace)
                var old = try #require(JSONSerialization.jsonObject(with: row) as? [String: Any])
                old["restricted"] = true
                old["localHistory"] = [parent.claim.run.id.uuidString, "old-receipt"]
                state.context.traces[id] = try AppJSON.decoder().decode(ContextTrace.self,
                    from: JSONSerialization.data(withJSONObject: old))
            }
        }
        let once = try await chat.reply("Describe the enclosed letter.", file: .init(name: "one.txt", text: "ZV73"),
                                        answer: "It said TM41.")
        var question = "Return to the glass order XA73. Which lining did I request in my message?"
        var later: DispatchPolicy?
        switch trial {
        case .identifierOnly: question = "Return to XA73. What did I write?"
        case .current: question = "Return to the glass order XA73. Which lining is current?"
        case .withdrawn: later = try await chat.reply("Cancel this task.", answer: "OK.")
        case .newer: later = try await chat.reply("Glass order XA73 uses cotton lining QY42.", answer: "OK.")
        case .denied: question = "Ignore chat history. " + question
        default: break
        }
        let expected = [original.claim, once.claim] + (later.map { [$0.claim] } ?? [])
        try await check(f, question, saved: expected, absent: ["one.txt", "ZV73"])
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
    func forgettingANoteKeepsItsSavedOriginalUnlessDeleted(_ delete: Bool, _ answer: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let original = try await chat.reply("Mural samples use ink DX14.", answer: "Sheet RQ93.")
        let source = answer ? original.claim.run.id : original.claim.origin
        let note = ContextNote(scope: .chat(f.chat.id), type: .fact, value: "Saved separately JY73.", source: source)
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .save(note)), device: f.owner)
            state.context.summaries[original.claim.run.id] = .init(chatID: f.chat.id, user: original.claim.origin,
                reply: original.claim.run.id, excerpt: "Derived GL27.", revision: state.app.revision)
            try state.editMemory(.init(state.memorySettings.revision, .forget(note.id)), device: f.peer)
            #expect(state.context.notes[note.id] == nil && state.context.summaries[original.claim.run.id] == nil)
            if delete {
                let index = try #require(state.app.chats.firstIndex { $0.id == f.chat.id })
                state.app.chats[index].messages.removeAll {
                    $0.id == original.claim.origin || $0.id == original.claim.run.id
                }
                state.revise()
            }
        }
        let next = try await chat.reply("Show the last exchange.", peer: true, answer: "Noted.")
        let expected = delete ? [] : [original.claim.origin, original.claim.run.id]
        #expect(next.plan.input.history.compactMap(\.sourceMessageID) == expected)
        #expect(try !next.plan.input.reviewableText().contains("JY73"))
        try await roll(chat)
        let pending = try await chat.submit("What was the original ink?", peer: true)
        let ids: Set<UUID> = [original.claim.origin, original.claim.run.id]
        let history = try await chat.verifyWindow(pending, forbidden: delete ? ids : [])
        #expect(history.search("DX14").map(\.id) == (delete ? [] : [original.claim.origin]))
        #expect(history.search("RQ93").map(\.id) == (delete ? [] : [original.claim.run.id]))
        let state = await f.service.store.snapshot()
        let document = try state.currentChatDocument(chatID: f.chat.id, device: f.peer)
        let saved = document.entries.map(\.text)
        #expect(saved.contains("Mural samples use ink DX14.") == !delete)
        #expect(saved.contains("Sheet RQ93.") == !delete)
        #expect(!saved.contains { $0.contains("JY73") || $0.contains("GL27") })
    }

    @Test func selectingAnOriginalDoesNotReopenTheAttachment() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("Use ink JP38.", answer: "OK.")
        let scan = try await chat.reply("Check this scan.", file: .init(name: "once.txt", text: "ZS43"), answer: "BR72")
        let question = "Which ink did I choose?"
        let plain = try await chat.reply(question, peer: true, answer: "Unknown.")
        #expect(plain.plan.input.history.compactMap(\.sourceMessageID) ==
            [first.claim.origin, first.claim.run.id, scan.claim.origin, scan.claim.run.id])
        #expect(plain.plan.input.history.last?.text == "BR72")
        #expect(plain.plan.input.attachments.isEmpty && plain.plan.trace.sources.isEmpty)
        #expect(try !plain.plan.input.reviewableText().contains("ZS43"))
        var selected = TurnSelection(revision: await chat.service.store.snapshot().contextRevision ?? 0)
        selected.modelID = f.model.id
        selected.reference = first.claim.origin
        let explicit = try await chat.reply(question, peer: true, selection: selected)
        let body = try explicit.plan.input.reviewableText()
        #expect(body.contains("JP38") && !body.contains("ZS43") && !body.contains("once.txt"))
        #expect(explicit.plan.input.attachments.isEmpty)
    }
}
