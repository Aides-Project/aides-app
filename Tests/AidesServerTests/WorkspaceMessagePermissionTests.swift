import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct WorkspaceMessagePermissionTests {
    /// A stale signed locator must not resolve to the next surviving pair.
    private func removePair(containing id: UUID, from state: inout ServerState) throws {
        let slot = try #require(state.app.chats.firstIndex { $0.messages.contains { $0.id == id } })
        let rows = state.app.chats[slot].messages
        let index = try #require(rows.firstIndex { $0.id == id })
        let start = rows[index].role == .user ? index : index - 1
        try #require(start >= 0 && start + 1 < rows.count)
        try #require(rows[start].role == .user && rows[start + 1].role == .assistant)
        state.app.chats[slot].messages.removeSubrange(start...(start + 1))
        state.revise()
    }

    private func seed(_ f: OperationFixture) async throws -> Chat {
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("The Stonehaven stage is painted cedar red.", answer: "Independent reply: DUSK53.")
        let destination = Chat(title: "Poster notes", role: .task)
        try await f.service.store.update { state in
            state.app.chats.append(destination)
            state.revise()
        }
        return destination
    }

    private func submit(_ f: OperationFixture, in chat: Chat, selected: WorkspaceSource? = nil,
                        lookup: Bool = false, isolated: Bool = false, reopened: AidesService? = nil) async throws -> ClaimedReply {
        let service = reopened ?? f.service
        let state = await service.store.snapshot()
        var choice = TurnSelection(revision: try #require(state.contextRevision))
        choice.modelID = f.model.id
        choice.preferenceRevision = state.app.settings.preferenceRevision
        choice.lookup = lookup
        if isolated { choice.messageOnly = true }
        if let selected { choice.workspaceSources = [selected] }
        let message = NewMessage(text: selected == nil ? "Find Stonehaven in the workspace." : "What color was chosen?",
            modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selected == nil && !lookup && !isolated ? nil : choice,
            expectedRoute: try #require(ChatModelRoute(f.model, in: state.app)), requestID: UUID())
        _ = try await service.message(in: chat.id, input: message, deviceID: f.peer)
        return try #require(try await service.store.claimQueuedReply())
    }

    @Test func workspaceLookupCarriesEarlierOpenPagesAcrossDifferentSearches() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let conversation = ContinuityConversation(fixture: f)
        let destination = try await seed(f)
        let names = ["Riverside", "Brambles", "Glendale", "Clover"]
        let tokens = ["POND186", "EDGE405", "LIME027", "JET843", "SAGE612", "PINK104"]
        let pages = tokens.map { marker in
            String(repeating: "x", count: ReviewedInterval.messageBytes - marker.utf8.count) + marker
        }
        // The first original contains three complete 4 KiB pages. The others
        // put the useful detail beyond both a search hit and a short preview.
        let bodies = [pages.prefix(3).joined()] + tokens.dropFirst(3).map {
            String(repeating: "y", count: 600) + $0
        }
        for (name, body) in zip(names, bodies) {
            try await conversation.reply("Report for \(name)", answer: body)
        }
        let claim = try await submit(f, in: destination)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let live = fixedState(state)
        var model = f.model
        model.contextLength = 16_384
        var turn = try await session(conversation, pin: pin, work: claim.run, state: state)
        var seen = 0
        var first = ""
        var initialReply: ContextPlan?
        func inspect(_ plan: ContextPlan, count: Int) throws {
            let text = try plan.input.reviewableText()
            for (index, token) in tokens.enumerated() {
                let visible = text.contains(token)
                #expect(visible == (index < count), "after \(count) reads, marker \(index)")
            }
            try plan.dependencies.validate(pin, state: state, registry: conversation.registry)
        }
        _ = try turn.plan(.lookup, model: model)
        for (index, name) in names.enumerated() {
            let query = #"{"requests":[{"op":"search_workspace","query":"\#(name)","pairs":true}]}"#
            _ = try await turn.evaluate(query, latest: live)
            let directory = try turn.plan(.lookup, model: model)
            try inspect(directory, count: seen)
            let text = try directory.input.reviewableText()
            let handle = try #require(turn.offers.first {
                $0.op == "read_workspace" && text.contains("\($0.handle) C1 P\(index + 1) assistant")
            }?.handle)
            if index == 0 { first = handle }
            for page in 0..<(index == 0 ? 3 : 1) {
                let start = page * ReviewedInterval.messageBytes
                let open = #"{"requests":[{"op":"read_workspace","handle":"\#(handle)","offset":\#(start)}]}"#
                _ = try await turn.evaluate(open, latest: live)
                seen += 1
                try inspect(turn.plan(.lookup, model: model), count: seen)
                let reply = try turn.plan(.reply, model: model)
                try inspect(reply, count: seen)
                if seen == 3 {
                    initialReply = reply
                    #expect(reply.input.blocks.contains { $0.kind == .reference && $0.text == bodies[0] })

                    // Use the same verified reads, without a g-page action.
                    // Only request fitting changes. An omitted older page is
                    // still available at its exact previously issued offset.
                    var small = model
                    small.contextLength = 8192
                    var narrow = turn
                    let partial = try narrow.plan(.lookup, model: small)
                    let preview = try partial.input.reviewableText()
                    #expect(!preview.contains(tokens[0]) && preview.contains(tokens[2]))
                    #expect(preview.contains("Previous offset 4096") && preview.contains("folded"))
                    #expect(narrow.offers.contains { $0.handle == handle })
                    let limited = try narrow.plan(.reply, model: small)
                    let citation = try #require(limited.trace.sources.first { $0.location.workspaceSource != nil })
                    let block = try #require(limited.input.blocks.first { $0.citation == citation.id })
                    #expect(block.text.hasSuffix(pages[2]) && !block.text.contains(tokens[0]))
                    var snapshot = state
                    snapshot.context.traces[claim.run.id] = limited.trace
                    #expect(try snapshot.receivedOrdinaryPage(task: claim.run.id, key: citation.id,
                                                              original: bodies[0]) == block.text)
                    let earlier = #"{"requests":[{"op":"read_workspace","handle":"\#(handle)","offset":4096}]}"#
                    _ = try await narrow.evaluate(earlier, latest: live)
                    let previous = try narrow.plan(.lookup, model: small).input.reviewableText()
                    #expect(previous.contains(tokens[1]) && previous.contains("Previous offset 0"))
                    try inspect(narrow.plan(.reply, model: model), count: 3)
                }
            }
        }
        let full = try turn.plan(.reply, model: model)
        #expect(full.trace.sources.filter { $0.location.workspaceSource != nil }.count == 4)
        var changed = state
        let record = try #require(initialReply?.trace.sources.first { $0.location.workspaceSource != nil })
        let sourceChat = try #require(state.app.chats.first { $0.id == f.chat.id })
        let origin = try #require(sourceChat.messages.firstIndex { $0.id == record.location.id })
        try #require(origin > 0 && sourceChat.messages[origin - 1].role == .user)
        try removePair(containing: sourceChat.messages[origin - 1].id, from: &changed)
        #expect(throws: (any Error).self) {
            try full.dependencies.validate(pin, state: changed, registry: conversation.registry)
        }
        let retained = try turn.plan(.lookup, model: model)
        #expect(throws: (any Error).self) {
            try retained.dependencies.validate(pin, state: changed, registry: conversation.registry)
        }
        #expect(turn.offers.contains { $0.handle == first })
    }

    @Test func pairedSearchNeedsAnOpenForEachSideAndIssuesExactContinuationBytes() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let destination = try await seed(f)
        let question = "Kestrel: Which plate won?"
        let opening = String(repeating: "甲", count: 1365)
        let answer = opening + "🌕 Revised to VENETIAN7."
        try await chat.reply(question, answer: answer)
        let claim = try await submit(f, in: destination)
        let state = await f.service.store.snapshot()
        var pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let latest = fixedState(state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
                                         registry: chat.registry, base: base)
        _ = try turn.plan(.lookup, model: f.model)
        let query = #"{"requests":[{"op":"search_workspace","query":"Kestrel","pairs":true}]}"#
        let search = try await turn.evaluate(query, latest: latest)
        #expect(search.verified == 0)
        let directory = try turn.plan(.lookup, model: f.model).input.reviewableText()
        let handles = turn.offers.filter { $0.op == "read_workspace" }.map(\.handle)
        try #require(handles.count == 2)
        let user = try #require(handles.first { directory.contains("\($0) C1 P1 user") })
        let reply = try #require(handles.first { directory.contains("\($0) C1 P1 assistant") })
        #expect(user != reply && !directory.contains("DUSK53") && !directory.contains("VENETIAN7"))
        let read = #"{"requests":[{"op":"read_workspace","handle":"\#(reply)"}]}"#
        let first = try await turn.evaluate(read, latest: latest)
        #expect(first.verified == 1)
        let frame = try turn.plan(.lookup, model: f.model).input.reviewableText()
        #expect(frame.contains("Next offset 4095") && !frame.contains("VENETIAN7"))
        let half = try turn.plan(.reply, model: f.model)
        let halfText = try half.input.reviewableText()
        #expect(halfText.contains(opening) && !halfText.contains("🌕") && !halfText.contains(question))
        let point = try #require(half.trace.sources.first)
        var snapshot = state
        snapshot.context.traces[claim.run.id] = half.trace
        #expect(try snapshot.receivedOrdinaryPage(task: claim.run.id, key: point.id, original: answer) == opening)
        let bad = #"{"requests":[{"op":"read_workspace","handle":"\#(reply)","offset":4096}]}"#
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(bad, latest: latest) }
        #expect(turn.reads == 2)
        let next = #"{"requests":[{"op":"read_workspace","handle":"\#(reply)","offset":4095},{"op":"read_workspace","handle":"\#(user)"}]}"#
        let opened = try await turn.evaluate(next, latest: latest)
        #expect(opened.verified == 2 && turn.reads == 4)
        let plan = try turn.plan(.reply, model: f.model)
        let final = try plan.input.reviewableText()
        #expect(final.contains(answer) && final.contains(question) && !final.contains("DUSK53"))
        let originals = plan.trace.sources.compactMap(\.location.workspaceSource)
        #expect(Set(originals.compactMap(\.position)) == ["user","assistant"])
        let bytes = try AppJSON.encoder().encode(turn.evidence())
        let journal = String(decoding: bytes, as: UTF8.self)
        for text in [reply, user, "Kestrel", "VENETIAN7", "🌕"] { #expect(!journal.contains(text)) }
        let evidence = try AppJSON.decoder().decode(VerifiedEvidence.self, from: bytes)
        pin.attemptID = UUID()
        pin.lookupCount = turn.calls
        var reopened = state
        reopened.context.requests[claim.run.id] = pin
        let live = fixedState(reopened)
        var resumed = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
                                             registry: chat.registry, base: base, recovering: true)
        try await resumed.restore(evidence, latest: live)
        let restored = try resumed.plan(.lookup, model: f.model).input.reviewableText()
        #expect(!restored.contains(user) && !restored.contains(reply))
        await #expect(throws: LookupFailure.self) { try await resumed.evaluate(next, latest: live) }
        let delivered = try resumed.plan(.reply, model: f.model).input.reviewableText()
        #expect(delivered.contains(answer) && delivered.contains(question))
        let origin = try #require(originals.first { $0.position == "user" })
        try removePair(containing: origin.id, from: &reopened)
        for source in originals {
            #expect(throws: (any Error).self) { try reopened.validateWorkspaceSource(source, for: pin) }
        }
        var stale = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
                                           registry: chat.registry, base: base, recovering: true)
        await #expect(throws: (any Error).self) { try await stale.restore(evidence, latest: fixedState(reopened)) }
    }

    @Test func savedCorrectionsMatchTheOriginalAndTheFinalInstructionAfterReopen() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let conversation = ContinuityConversation(fixture: f)
        let parent = try await submit(f, in: f.chat)
        let initial = "Find Stonehaven in the workspace."
        let changes = ["Switch to AbbeyPier.", "Use ValleySquare instead."]
        for change in changes { try await f.sendFollowUp(to: parent, mode: .steer, change) }
        let transport = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                    exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: f.service.host, store: f.service.store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: transport)
        let runtime = AgentRuntime(parent, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: conversation.registry, useLoop: true)
        let status = await ModelClient.$stubReceiver.withValue({ request in
            let planning = Flagship.Frame.isLookup(request.context.applicationInstructions)
            return ModelOutput(text: planning ? #"{"action":"answer"}"# : "Received.", inputTokens: 9, outputTokens: 3)
        }) { await runtime.run() }
        try #require(status == .completed)
        let expected = try ModelContext.priorUserText(initial, updates: changes)
        let next = try await conversation.reply("Next note.", answer: "OK.")
        #expect(next.plan.input.history.first { $0.sourceMessageID == parent.origin }?.text == expected)
        // Move the edited exchange beyond the local rolling byte window.
        for index in 1...8 {
            try await conversation.reply("Separate note \(index)", answer: String(repeating: "leaf ", count: 720))
        }
        let engine = OperationGateway(registry: conversation.registry)
        for restart in [false, true] {
            // Never borrow a running attempt from the preceding process.
            let service = restart ? try await AidesService(host: f.service.host) : f.service
            let current = try await submit(f, in: f.chat, lookup: true, reopened: service)
            let state = await service.store.snapshot()
            let view = try state.currentChatDocument(chatID: f.chat.id, device: f.owner)
            #expect(view.entries.prefix(4).map(\.text) == [initial] + changes + ["Received."])
            let pin = try #require(state.context.requests[current.run.id])
            let draft = OptionsRequest(f.chat)
            let chat = try #require(state.app.chats.first { $0.id == f.chat.id })
            let history = ChatHistory(state, chat: chat, before: chat.messages.count - 1, work: current.run, local: true)
            try #require(history.earlier.contains { $0.id == parent.origin })
            for query in ["Stonehaven", "AbbeyPier", "ValleySquare"] {
                let found = history.search(query)
                #expect(found.contains { $0.id == parent.origin && $0.text == expected })
                let search = WorkspaceSearchRequest(workspace: pin.scope.workspaceID, draft: draft,
                                                    query: query, kind: .message)
                for caller in [WorkspaceCaller.page(device: f.owner, draft: draft), .run(pin)] {
                    let page = try await engine.searchWorkspace(search, caller: caller, in: state)
                    let hit = try #require(page.hits.first { $0.source.id == parent.origin })
                    let body = try await engine.readWorkspace(hit.source, caller: caller, in: state)
                    #expect(body.utf8.elementsEqual(expected.utf8))
                }
            }
            if !restart {
                let plan = try await conversation.plan(current)
                try await conversation.complete(current, plan, answer: "All right.")
            }
        }
    }

    @Test func sameChatLookupReadsSavedTextOnlyAndKeepsWithdrawalsSeparate() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let conversation = ContinuityConversation(fixture: f)
        let user = "Where is the marigold crate?"
        let answer = "Inside the north greenhouse."
        let first = try await conversation.reply(user, answer: answer)
        for number in 1...8 {
            try await conversation.reply("Other note \(number)", answer: "Receipt \(number)")
        }
        let claim = try await submit(f, in: f.chat, lookup: true)
        let snapshot = await f.service.store.snapshot()
        let pin = try #require(snapshot.context.requests[claim.run.id])
        let gateway = OperationGateway(registry: conversation.registry)
        let search = WorkspaceSearchRequest(workspace: pin.scope.workspaceID, draft: OptionsRequest(f.chat),
                                             query: "marigold", kind: .message)
        for old in [false, true] {
            var state = snapshot
            let task = first.claim.run.id
            let origin = first.claim.origin
            if old {
                state.context.requests[task] = nil
                state.context.traces[task] = nil
                state.runs.removeAll { $0.id == task }
            } else {
                state.context.traces[task]?.restricted = true
            }
            // Remove the separate remembered fact, leaving the chat intact.
            state.context.forgotten[origin] = true
            state.context.forgotten[task] = true
            let calls = Set(state.context.calls.keys)
            let result = try await gateway.searchWorkspace(search, caller: .run(pin), in: state,
                                                           conversationPairs: true)
            try #require(Set(result.hits.map(\.source.id)) == [origin, task])
            for hit in result.hits {
                let text = try await gateway.readWorkspace(hit.source, caller: .run(pin), in: state)
                #expect(text == (hit.source.id == origin ? user : answer))
                // A signed hit in this turn cannot serve as a different
                // chat's source grant, or reopen an unavailable reference.
                #expect(throws: (any Error).self) { try state.validateWorkspaceSource(hit.source) }
            }
            #expect(Set(state.context.calls.keys) == calls)
            let document = try state.currentChatDocument(chatID: f.chat.id, device: f.peer)
            #expect(document.entries.prefix(2).map(\.text) == [user, answer])
            let saved = try state.liveDocument(pin)
            #expect(saved.pairs.first?.reply.id == task)
            try removePair(containing: origin, from: &state)
            for hit in result.hits {
                await #expect(throws: (any Error).self) {
                    try await gateway.readWorkspace(hit.source, caller: .run(pin), in: state)
                }
            }
            let after = try state.currentChatDocument(chatID: f.chat.id, device: f.peer)
            #expect(!after.entries.contains { $0.text == user || $0.text == answer })
            #expect(after.entries.count == 16)
        }
    }

    @Test func aRejectedPreviewCannotMakeItsUnmatchedPartnerDiscoverable() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let destination = try await seed(f)
        // At the adapter's 72-character excerpt boundary the prefix of a
        // longer identifier disappears. The projected excerpt now matches
        // the credential grammar even though the complete message did not.
        let excerpt = "Bearer " + String(repeating: "q", count: 64) + " AmberBeacon"
        let answer = "exampleIdentifier" + excerpt
        try #require(ModelContent.classify(answer) == .ordinary)
        try #require(ModelContent.classify(excerpt) == .credential)
        try await chat.reply("Which stamp is on the envelopes?", answer: answer)
        let claim = try await submit(f, in: destination)
        let state = await f.service.store.snapshot()
        let request = try #require(state.context.requests[claim.run.id])
        let gateway = OperationGateway(registry: chat.registry)
        func find(_ query: String, pairs: Bool) async throws -> WorkspaceSearchPage {
            let search = WorkspaceSearchRequest(workspace: request.scope.workspaceID,
                draft: OptionsRequest(destination), query: query, kind: .message)
            return try await gateway.searchWorkspace(search, caller: .run(request), in: state, conversationPairs: pairs)
        }
        let direct = try await find("AmberBeacon", pairs: false)
        #expect(direct.total == 0 && direct.hits.isEmpty)
        let paired = try await find("AmberBeacon", pairs: true)
        #expect(paired.total == 0 && paired.hits.isEmpty && paired.nextCursor == nil)
        let visible = try await find("envelopes", pairs: false)
        #expect(visible.hits.map(\.source.messageAuthor) == [.user])
        let full = try await find("envelopes", pairs: true)
        #expect(full.hits.map(\.source.messageAuthor) == [.user, .assistant])
    }

    @Test(arguments: [false, true])
    func pausedChatPermitsOnlyTheExactSelectedMessage(_ lookup: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let destination = try await seed(f)
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .automatic(.chat(f.chat.id), false)), device: f.owner)
        }
        let snapshot = await f.service.store.snapshot()
        let draft = OptionsRequest(destination)
        let gateway = OperationGateway(registry: chat.registry)
        let page = WorkspaceCaller.page(device: f.peer, draft: draft)
        let workspace = try #require(snapshot.workspaceID)
        let search = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: "Stonehaven", kind: .message)
        let candidates = try await gateway.searchWorkspace(search, caller: page, in: snapshot)
        let chosen = try #require(candidates.hits.first?.source)
        let other = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: "DUSK53", kind: .message)
        let neighbors = try await gateway.searchWorkspace(other, caller: page, in: snapshot)
        let sibling = try #require(neighbors.hits.first?.source)
        #expect(chosen.localOnly && chosen.chat == f.chat.id && sibling.chat == chosen.chat && sibling.id != chosen.id)
        #expect(try await gateway.readWorkspace(chosen, caller: page, in: snapshot).contains("cedar red"))

        let cloud = ModelProfile(name: "Synthetic cloud", kind: .openAI, endpoint: "", model: "test")
        var proposed = TurnSelection(revision: snapshot.contextRevision ?? 0)
        proposed.modelID = cloud.id
        proposed.workspaceSources = [chosen]
        #expect(throws: (any Error).self) { try snapshot.validateSelection(proposed, chat: destination, model: cloud) }

        let claim = try await submit(f, in: destination, selected: chosen, lookup: lookup)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        #expect(pin.selection?.workspaceSources == [chosen])
        #expect(pin.selection?.lookup == lookup)
        #expect(pin.basis?.blocksDiscovery == false && pin.permitsWorkspaceDiscovery)
        #expect(pin.basis?.workspaceRead?.hasSearchTargets == false)
        for query in [search, other] {
            // The exact selected origin does not unpause its chat or expose its neighbors.
            #expect(try await gateway.searchWorkspace(query, caller: .run(pin), in: state).hits.isEmpty)
        }
        await #expect(throws: (any Error).self) { try await gateway.readWorkspace(sibling, caller: .run(pin), in: state) }
        let plan = try await chat.plan(claim)
        #expect(plan.dependencies.mandatory.contains(.workspace(chosen)))
        #expect(plan.trace.sources.compactMap(\.location.workspaceSource) == [chosen])
        let text = try plan.input.reviewableText()
        #expect(text.contains("cedar red") && !text.contains("DUSK53"))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        let restored = try AppJSON.decoder().decode(ContextRequest.self, from: AppJSON.encoder().encode(pin))
        var reopened = state
        reopened.context.requests[claim.run.id] = restored
        try reopened.editMemory(.init(reopened.contextRevision ?? 0, .automatic(.chat(f.chat.id), true)), device: f.owner)
        try policy.validate(reopened)
        try reopened.validateWorkspaceSource(chosen, for: restored)
        #expect(throws: (any Error).self) { try reopened.validateWorkspaceSource(sibling, for: restored) }

        var revoked = state
        try removePair(containing: chosen.id, from: &revoked)
        #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
        try await chat.complete(claim, plan)
        let completed = await f.service.store.snapshot()
        #expect(completed.runs.first { $0.id == claim.run.id }?.status == .completed)
    }

    @Test func reversePicksUseOriginalRolesAndPositionsEvenWithIdenticalText() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let destination = try await seed(f)
        let same = "Kestrel says user message · original order 1/2 · full text · read-only"
        try await chat.reply(same, answer: same)
        let state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let draft = OptionsRequest(destination)
        let gateway = OperationGateway(registry: chat.registry)
        let input = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: "Kestrel", kind: .message)
        let hits = try await gateway.searchWorkspace(input, caller: .page(device: f.peer, draft: draft), in: state)
        let sources = hits.hits.map(\.source).filter { $0.chat == f.chat.id }
        let user = try #require(sources.first { $0.position == "user" })
        let assistant = try #require(sources.first { $0.position == "assistant" })
        var choice = TurnSelection(revision: state.contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.workspaceSources = [assistant, user]
        let question = NewMessage(text: "Who spoke first?", modelID: f.model.id, approveCloud: false,
                                  cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                  toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice)
        _ = try await f.service.message(in: destination.id, input: question, deviceID: f.peer)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let plan = try await chat.plan(claim)
        let messages = plan.trace.sources.filter { $0.location.workspaceSource?.kind == .message }
        #expect(messages.compactMap(\.location.workspaceSource) == [user, assistant])
        #expect(messages.map(\.label) == [
            "User message · original order 1/2 · full text · read-only",
            "Assistant reply · original order 2/2 · full text · read-only"
        ])
        #expect(try plan.input.reviewableText().contains("Assistant reply · original order 2/2"))
        #expect(try plan.input.reviewableText().components(separatedBy: same).count == 3)
    }

    @Test(arguments: ["AAB", "ABB", "ABA"])
    func mixedPicksGiveOnlyChatLocalOrderAndTransientGroups(_ pattern: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let destination = try await seed(f)
        let title = "HiddenLighthouse58"
        let a = Chat(title: title, role: .task)
        let b = Chat(title: title, role: .task)
        try await f.service.store.update { state in
            state.app.chats.append(contentsOf: [a, b])
            state.revise()
        }
        let same = "Riverglass drawing"
        for origin in [b, a, a, b] {
            let input = NewMessage(text: same, modelID: f.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil)
            _ = try await f.service.message(in: origin.id, input: input, deviceID: f.owner)
            let claim = try #require(try await f.service.store.claimQueuedReply())
            let plan = try await chat.plan(claim)
            try await chat.complete(claim, plan, answer: "UnselectedEcho82")
        }
        let state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let draft = OptionsRequest(destination)
        let search = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: "Riverglass", kind: .message)
        let hits = try await OperationGateway(registry: chat.registry).searchWorkspace(search,
            caller: .page(device: f.peer, draft: draft), in: state)
        func pair(_ id: UUID) throws -> [WorkspaceSource] {
            let origin = try #require(state.app.chats.first { $0.id == id })
            return try origin.messages.filter { $0.role == .user }.map { message in
                try #require(hits.hits.first { $0.source.chat == id && $0.source.id == message.id }?.source)
            }
        }
        let left = try pair(a.id)
        let right = try pair(b.id)
        try #require(left.count == 2 && right.count == 2)
        let input: [WorkspaceSource], sorted: [WorkspaceSource], labels: [String]
        let first = "chat group 1 · original order 1/2"
        let second = "chat group 1 · original order 2/2"
        switch pattern {
        case "AAB":
            input = [left[1], left[0], right[0]]
            sorted = [left[0], left[1], right[0]]
            labels = [first, second, "chat group 2"]
        case "ABB":
            input = [left[0], right[1], right[0]]
            sorted = [left[0], right[0], right[1]]
            labels = ["chat group 1", "chat group 2 · original order 1/2", "chat group 2 · original order 2/2"]
        default:
            input = [left[1], right[0], left[0]]
            sorted = [left[0], right[0], left[1]]
            labels = [first, "chat group 2", second]
        }
        var choice = TurnSelection(revision: try #require(state.contextRevision))
        choice.modelID = f.model.id
        choice.workspaceSources = input
        let question = NewMessage(text: "Which excerpts share a conversation?", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice)
        _ = try await f.service.message(in: destination.id, input: question, deviceID: f.peer)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let plan = try await chat.plan(claim)
        let sources = plan.trace.sources.filter { $0.location.workspaceSource?.kind == .message }
        #expect(sources.compactMap(\.location.workspaceSource) == sorted)
        #expect(sources.map(\.label) == labels.map { "User message · \($0) · full text · read-only" })
        let text = try plan.input.reviewableText()
        #expect(text.contains("Never infer chronology across groups."))
        #expect(sources.allSatisfy { text.contains($0.label) })
        #expect(text.components(separatedBy: same).count == 4)
        #expect(!text.contains(title) && !text.contains("UnselectedEcho82"))
        for id in [a.id, b.id] + input.map(\.id) { #expect(!text.localizedCaseInsensitiveContains(id.uuidString)) }
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        var live = await f.service.store.snapshot()
        try policy.validate(live)
        try removePair(containing: right[0].id, from: &live)
        #expect(throws: ApprovalExpired.self) { try policy.validate(live) }
    }

    @Test func oneStalePickInvalidatesTheGroupWithoutSelectingNeighbouringReplies() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let destination = try await seed(f)
        try await chat.reply("Northbridge framing. " + String(repeating: "plan ", count: 900) + "END_OF_PLAN",
                             answer: "Separate answer DUSK54.")
        let state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let draft = OptionsRequest(destination)
        let gateway = OperationGateway(registry: chat.registry)
        var picks = [WorkspaceSource]()
        for query in ["Stonehaven", "Northbridge"] {
            let input = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: query, kind: .message)
            let hits = try await gateway.searchWorkspace(input, caller: .page(device: f.peer, draft: draft), in: state)
            picks.append(try #require(hits.hits.first(where: {
                $0.source.chat == f.chat.id && $0.source.position == MessageRole.user.rawValue
            })?.source))
        }
        var choice = TurnSelection(revision: state.contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.workspaceSources = Array(picks.reversed())
        let input = NewMessage(text: "Compare my two selections.", modelID: f.model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice)
        _ = try await f.service.message(in: destination.id, input: input, deviceID: f.peer)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let accepted = await f.service.store.snapshot()
        let pin = try #require(accepted.context.requests[claim.run.id])
        let plan = try await chat.plan(claim)
        let text = try plan.input.reviewableText()
        #expect(text.contains("cedar red") && text.contains("Northbridge"))
        #expect(!text.contains("DUSK53") && !text.contains("DUSK54") && !text.contains("END_OF_PLAN"))
        #expect(plan.trace.omissions.contains("Only a bounded workspace excerpt was used."))
        #expect(picks.allSatisfy { plan.dependencies.mandatory.contains(.workspace($0)) })
        let messages = plan.trace.sources.filter { $0.location.workspaceSource?.kind == .message }
        #expect(messages.compactMap(\.location.workspaceSource) == picks)
        #expect(messages.map(\.label) == [
            "User message · original order 1/2 · full text · read-only",
            "User message · original order 2/2 · excerpt · read-only"
        ])
        #expect(!text.contains(f.chat.id.uuidString) && picks.allSatisfy { !text.contains($0.id.uuidString) })
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(accepted)

        // The user's original picks stay mandatory and in transcript order
        // when an ordinary lookup continues through the second original.
        var reading = try await session(chat, pin: pin, work: claim.run, state: accepted)
        let latest = fixedState(accepted)
        _ = try reading.plan(.lookup, model: f.model)
        let search = #"{"requests":[{"op":"search_workspace","query":"Northbridge"}]}"#
        _ = try await reading.evaluate(search, latest: latest)
        _ = try reading.plan(.lookup, model: f.model)
        let handles = reading.offers.filter { $0.op == "read_workspace" }.map(\.handle)
        try #require(handles.count == 1)
        for offset in [0, 4096] {
            let open = #"{"requests":[{"op":"read_workspace","handle":"\#(handles[0])","offset":\#(offset)}]}"#
            _ = try await reading.evaluate(open, latest: latest)
            _ = try reading.plan(.lookup, model: f.model)
        }
        let expanded = try reading.plan(.reply, model: f.model)
        let refs = expanded.trace.sources.filter { $0.location.workspaceSource?.kind == .message }
        #expect(refs.compactMap(\.location.workspaceSource) == picks)
        #expect(refs.last?.label.contains("User message · original order 2/2") == true)
        #expect(picks.allSatisfy { expanded.dependencies.mandatory.contains(.workspace($0)) })
        let content = try expanded.input.reviewableText()
        #expect(content.contains("END_OF_PLAN") && content.contains("cedar red") && !content.contains("DUSK54"))
        try expanded.dependencies.validate(pin, state: accepted, registry: chat.registry)
        var reordered = accepted
        let owner = try #require(reordered.app.chats.firstIndex { $0.id == f.chat.id })
        let original = reordered.app.chats[owner].messages
        reordered.app.chats[owner].messages = Array(original.suffix(2)) + original.dropLast(2)
        #expect(throws: ApprovalExpired.self) { try policy.validate(reordered) }
        var changed = accepted
        try removePair(containing: picks[1].id, from: &changed)
        try changed.validateWorkspaceSource(picks[0], for: pin)
        #expect(throws: ApprovalExpired.self) { try policy.validate(changed) }
        await #expect(throws: (any Error).self) {
            try await session(chat, pin: pin, work: claim.run, state: changed, recovering: true)
        }
    }

    private func session(_ chat: ContinuityConversation, pin: ContextRequest, work: Run,
                         state: ServerState, recovering: Bool = false) async throws -> TurnSession {
        let model = chat.fixture.model
        let base = try ChatContextPreparation.prepare(work: work, model: model, snapshot: state)
        return try await TurnSession(pin, latest: fixedState(state), work: work, model: model,
                                     registry: chat.registry, base: base, recovering: recovering)
    }

    @Test(arguments: [false, true])
    func askingToSearchDoesNotOverrideIsolationOrReadAutomatically(_ isolated: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let destination = try await seed(f)
        let claim = try await submit(f, in: destination, isolated: isolated)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        #expect((pin.selection == nil) == !isolated)
        #expect((pin.basis?.workspaceRead != nil) == !isolated)
        var turn = try await session(chat, pin: pin, work: claim.run, state: state)
        #expect(turn.needsLookup == !isolated)
        if isolated {
            let search = #"{"requests":[{"op":"search_workspace","query":"Stonehaven"}]}"#
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(search, latest: fixedState(state)) }
        }
        #expect(turn.reads == 0)
        let plan = try turn.plan(.reply, model: f.model)
        #expect(plan.input.currentMessage.text == "Find Stonehaven in the workspace.")
        #expect(plan.trace.sources.compactMap(\.location.workspaceSource).isEmpty)
        let text = try plan.input.reviewableText()
        #expect(!text.contains("cedar red") && !text.contains("DUSK53"))
    }

    @Test(arguments: [false, true])
    func aPausedSourceRevokesAutomaticDispatchAndRecoveryEvenAfterReenable(_ lookup: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let destination = try await seed(f)
        let claim = try await submit(f, in: destination, lookup: lookup)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        #expect((pin.selection?.lookup == true) == lookup && pin.selection?.workspaceSources == nil)
        #expect(pin.permitsWorkspaceDiscovery)
        #expect(pin.basis?.selectionPolicy == AppState.currentInputPolicy && pin.basis?.workspaceRead?.hasSearchTargets == true)
        var turn = try await session(chat, pin: pin, work: claim.run, state: state)
        let menu = try turn.plan(.lookup, model: f.model)
        #expect(try menu.input.reviewableText().contains("search_workspace"))
        let search = #"{"requests":[{"op":"search_workspace","query":"Stonehaven"}]}"#
        _ = try await turn.evaluate(search, latest: fixedState(state))
        let directory = try turn.plan(.lookup, model: f.model).input.reviewableText()
        let handle = try #require(directory.firstMatch(of: /w[0-9a-f]{12}/)?.output)
        let read = #"{"requests":[{"op":"read_workspace","handle":"\#(handle)"}]}"#
        let result = try await turn.evaluate(read, latest: fixedState(state))
        #expect(result.verified == 1)
        let plan = try turn.plan(.reply, model: f.model)
        let source = try #require(plan.trace.sources.compactMap(\.location.workspaceSource).first)
        #expect(source.chat == f.chat.id && source.kind == .message)
        #expect(try plan.input.reviewableText().contains("cedar red"))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(state)
        let checkpoint = try turn.evidence()
        let gateway = OperationGateway(registry: chat.registry)

        func restore(_ snapshot: ServerState) async throws {
            var copy = snapshot
            var resumedPin = pin
            resumedPin.attemptID = UUID()
            resumedPin.lookupCount = 2
            copy.context.requests[claim.run.id] = resumedPin
            var resumed = try await session(chat, pin: resumedPin, work: claim.run, state: copy, recovering: true)
            try await resumed.restore(checkpoint, latest: fixedState(copy))
            let restored = try resumed.plan(.reply, model: f.model)
            #expect(try restored.input.reviewableText().contains("cedar red"))
        }

        try await restore(state)
        // A stored pre-policy grant cannot be resumed as an explicit search.
        for version in [nil, 1, 2] as [Int?] {
            var legacy = state
            var oldPin = pin
            oldPin.basis?.selectionPolicy = version
            legacy.context.requests[claim.run.id] = oldPin
            #expect(throws: ApprovalExpired.self) { try policy.validate(legacy) }
            await #expect(throws: StorageError.self) {
                try await gateway.readWorkspace(source, caller: .run(oldPin), in: legacy)
            }
        }
        var unrelated = state
        let third = Chat(title: "Unrelated", role: .task)
        unrelated.app.chats.append(third)
        try unrelated.editMemory(.init(unrelated.contextRevision ?? 0, .automatic(.chat(third.id), false)), device: f.owner)
        try policy.validate(unrelated)
        try await restore(unrelated)

        let path: [ContextScope] = [.chat(f.chat.id), .project(f.project.id), .area(try #require(f.project.areaID)), .global]
        for scope in path {
            var current = state
            for enabled in [false, true] {
                try current.editMemory(.init(current.contextRevision ?? 0, .automatic(scope, enabled)), device: f.owner)
                let refreshed = try MemoryWorkspaceAdapter().freeze(in: current)
                #expect(MemoryWorkspaceAdapter().allows(source, frozen: refreshed, in: current) == enabled)
                #expect(throws: ApprovalExpired.self) { try policy.validate(current) }
                await #expect(throws: (any Error).self) { try await gateway.readWorkspace(source, caller: .run(pin), in: current) }
                await #expect(throws: (any Error).self) { try await restore(current) }
            }
        }
    }
}
