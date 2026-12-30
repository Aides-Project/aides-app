import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// The mock provider echoes the question. Inspect the dispatched context and
/// durable identities, never the quality of the synthetic answer.
struct ContinuityConversation {
    let fixture: OperationFixture
    var service: AidesService { fixture.service }
    var registry: ComponentRegistry { .init(workspace: service.host.directory) }

    func submit(_ question: String, peer: Bool = false, selection: TurnSelection? = nil,
                file: ChatFileAttachment? = nil) async throws -> ClaimedReply {
        let input = NewMessage(text: question, modelID: fixture.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: file.map { [$0] },
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection)
        _ = try await service.message(in: fixture.chat.id, input: input, deviceID: peer ? fixture.peer : fixture.owner)
        return try #require(try await service.store.claimQueuedReply())
    }

    func plan(_ claim: ClaimedReply) async throws -> ContextPlan {
        let state = await service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: fixture.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: fixture.model,
                                            registry: registry, base: base)
        return try session.plan(.reply, model: fixture.model)
    }

    func complete(_ claim: ClaimedReply, _ plan: ContextPlan, answer: String? = nil) async throws {
        let policy = DispatchPolicy(claim: claim, model: fixture.model, plan: plan, registry: registry)
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let sent = try await gateway.invoke(policy)
        let result = answer.map { CallResult(id: sent.id, output: .init(text: $0, inputTokens: nil, outputTokens: nil)) } ?? sent
        try await service.store.update { state in
            try policy.validate(state, verifyFiles: false)
            try state.completeReply(claim, model: policy.model, result: result, trace: plan.trace, history: plan.input.history)
        }
    }

    @discardableResult
    func reply(_ question: String, peer: Bool = false, selection: TurnSelection? = nil,
               file: ChatFileAttachment? = nil, answer: String? = nil) async throws -> DispatchPolicy {
        let claim = try await submit(question, peer: peer, selection: selection, file: file)
        let plan = try await plan(claim)
        try await complete(claim, plan, answer: answer)
        return DispatchPolicy(claim: claim, model: fixture.model, plan: plan, registry: registry)
    }
}

extension ContinuityConversation {
    /// Restore only the persisted parent links from a legacy local reply.
    /// Compute the same seal over real completed parents at the original
    /// cutoff. No new request should infer these links from a question.
    func restoreLegacyParents(_ parents: Set<UUID>, for child: ClaimedReply) async throws {
        try await service.store.update { state in
            let chat = try #require(state.app.chats.first { $0.id == child.run.chatID })
            let index = try #require(chat.messages.firstIndex { $0.id == child.origin })
            let history = ChatHistory(state, chat: chat, before: index, work: child.run, local: true)
            let pin = try #require(state.context.requests[child.run.id])
            let links = try #require(ChatHistory.LocalPair.links(parents, to: child.run.id, in: history.localPairs,
                                                                 cutoff: pin.historyEnd))
            var trace = try #require(state.context.traces[child.run.id])
            try #require(trace.localHistory == nil)
            trace.restricted = true
            trace.localReplayRevision = nil
            trace.localHistory = links
            state.context.traces[child.run.id] = trace
        }
    }
}

struct ChatContinuityTests {
    @Test func recurringHeadingCannotSelectUnrelatedOlderReports() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let header = "每周摘要\n"
        for (i, letter) in "风雨雪霜云山海江".enumerated() {
            let body = String(repeating:String(letter),count:860)
            let text = header + (i == 0 ? "停放位置 RU54。\n" : "") + body
            let sent = try await chat.reply(text,peer:i.isMultiple(of:2))
            #expect(sent.plan.trace.sources.isEmpty)
            #expect(!sent.plan.trace.restricted)
            #expect(sent.plan.input.history.count == min(8,i*2))
        }
        let claim = try await chat.submit(header + "停放位置是什么？")
        let plan = try await chat.plan(claim)
        #expect(try !plan.input.reviewableText().contains("RU54"))
        let state = await chat.service.store.snapshot()
        let thread = try #require(state.app.chats.first { $0.id == claim.run.chatID })
        let index = try #require(thread.messages.firstIndex { $0.id == claim.origin })
        let history = ChatHistory(state,chat:thread,before:index,work:claim.run,local:true)
        #expect(!history.search(header).isEmpty)
        #expect(history.search("RU54").contains { $0.role == .user })
    }

    @Test(arguments:[false,true]) func refittingShortHistoryDoesNotPromoteAnOriginalOrCorrection(_ initial: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        try await chat.reply("Our main visitor entrance pin is RY75.",answer:"Noted.")
        try await chat.reply("The secondary loading bay is SD82.",answer:"Thanks.")
        try await chat.reply("Correction, our main visitor entrance pin is DA59 now.",answer:"Understood.")
        for i in 0..<15 {
            try await chat.reply("Summarize this passage \(i). " + String(repeating:"An orange kite floated across the bay. ", count:7),
                                 answer:"Kite.")
        }
        let question = initial ? "What was the original main visitor entrance pin?" :
            "What is the current main visitor entrance pin?"
        let claim = try await chat.submit(question,peer:true)
        var plan = try await chat.plan(claim)
        var small = f.model
        small.contextLength = 4096
        let budget = ContextBudget(model:small,purpose:.reply)
        #expect(!budget.accommodates(plan.input))
        while !budget.accommodates(plan.input) { try #require(try plan.trimOptional()) }
        let sent = plan.input.history.filter { $0.role == .user }.map(\.text)
        let view = try await chat.verifyWindow(claim)
        #expect(sent == view.recent.filter { $0.role == .user }.map(\.text).suffix(sent.count).map { $0 })
        #expect(plan.input.currentMessage.text == question)
        #expect(plan.input.history.count % 2 == 0)
        try await chat.complete(claim,plan)
    }


    enum Scenario: String, CaseIterable {
        case match, english, goal, control
        var indexed: Bool { self == .goal || self == .english }

        var opening: String {
            // Keep every seed exactly 1,900 bytes. An uninterrupted run of
            // 40 letters disables safeNote indexing without changing replay.
            let token = self == .english ? "Cobalt" : "蓝杉"
            let pad = indexed ? String(repeating: "a ", count: 20) : String(repeating: "a", count: 40)
            let head = token + " " + pad + " " + String(repeating: "notes ", count: 64)
            let body = head + (self == .english ? "Limit 17. " : "限额十七。")
            return body.padding(toLength: body.count + 1900 - body.utf8.count, withPad: "z ", startingAt: 0)
                .dropLast() + "."
        }

        var questions: [String] {
            let filler = (2...6).map { String(repeating: "f\($0) ", count: 700) + "." }
            let query = switch self {
            case .match: "蓝杉两种方案"
            case .english: "Cobalt options"
            default: "描写晚霞"
            }
            let rest = self == .english
                ? ["Continue", "Use option two", "Correction, limit 29", "Sketch winter", "Go on"]
                : ["继续", "按第二个", "改为二十九", "换题，谈谈雪景", "接着说"]
            return [opening] + filler + [query] + rest
        }
    }

    @Test(arguments: Scenario.allCases)
    func acrossWindow(_ scenario: Scenario) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        var ids = [UUID: String]()
        var pairs = [[UUID]]()
        let start = ContinuousClock.now
        for (offset, text) in scenario.questions.enumerated() {
            let n = offset + 1
            let sent = try await chat.reply(text, peer: n == 9)
            let plan = sent.plan
            let input = plan.input
            let pair = [sent.claim.origin, sent.claim.run.id]
            ids[pair[0]] = "U\(n)"
            ids[pair[1]] = "A\(n)"
            let recent = input.history.compactMap(\.sourceMessageID)
            let sources = plan.trace.sources.filter { $0.kind == .history }
            let extra = sources.map(\.location.id)
            let all = recent + extra + [pair[0]]
            let duplicates = all.count - Set(all).count
            let goals = sources.filter { $0.label == "Earlier user goal" }.count
            let state = await chat.service.store.snapshot()
            let trace = try #require(state.context.traces[pair[1]])
            #expect(input.currentMessage.sourceMessageID == pair[0] && input.currentMessage.role == .user)
            #expect(input.history.map(\.role.rawValue) == (0..<recent.count).map { $0.isMultiple(of: 2) ? "user" : "assistant" })
            #expect(duplicates == 0)
            #expect(try input.inputBytes() == trace.estimatedBytes)
            #expect(input.blocks.filter { $0.kind == .history }.map(\.citation) == sources.map(\.id))
            let late = input.blocks.contains { $0.text.contains("十七") || $0.text.contains("Limit 17") }
            let history = recent.compactMap { ids[$0] }.joined(separator: ",")
            let blocks = extra.compactMap { ids[$0] }.joined(separator: ",")
            print("continuity \(scenario.rawValue) \(n) H=\(history) B=\(blocks) goals=\(goals) dup=\(duplicates) bytes=\(trace.estimatedBytes) restricted=\(trace.restricted) gaps=\(trace.omissions.count) late=\(late)")
            if n <= 6 {
                #expect(recent == pairs.flatMap { $0 })
                #expect(extra.isEmpty)
            }
            if n == 6 {
                #expect(state.app.chats[0].messages.reduce(0) { $0 + $1.text.utf8.count } > 24_000)
                #expect(state.context.summaries[pairs[0][1]] == nil)
            }
            if n >= 7 {
                #expect(goals == 0, "Unrelated goal at turn \(n)")
                #expect(recent == pairs.dropFirst().flatMap { $0 }, "Missing recent pair at turn \(n)")
                #expect(extra.isEmpty && !late)
                #expect(trace.localHistory == nil && trace.localMemory == nil)
            }
            pairs.append(pair)
        }
        print("continuity \(scenario.rawValue) elapsed=\(start.duration(to: .now))")
    }

    @Test func templateTrimForgetsDiscardedMatches() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let seed = Scenario.match.questions
        let first = try await chat.reply(seed[0])
        for text in seed[1...5] { try await chat.reply(text) }
        let claim = try await chat.submit(seed[6])
        var plan = try await chat.plan(claim)
        let removed = Set([first.claim.origin, first.claim.run.id])
        #expect(!plan.trace.sources.contains { removed.contains($0.location.id) })
        try #require(!plan.input.history.isEmpty)
        try #require(try plan.trimOptional())
        #expect(!plan.trace.restricted && plan.trace.sources.isEmpty)
        #expect(!plan.dependencies.uses.contains { use in
            if case let .history(id, _, _) = use { return removed.contains(id) }
            if case let .note(id, _) = use { return removed.contains(id) }
            return false
        })
        try await chat.complete(claim, plan)
        let follow = try await chat.reply("继续")
        #expect(follow.plan.input.history.suffix(2).compactMap(\.sourceMessageID) == [claim.origin, claim.run.id])
    }

    @Test func cancellationSelectionAndArchive() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("Alder")
        let cancelled = try await chat.submit("Skipped")
        _ = try await chat.service.cancelTask(cancelled.run.id, deviceID: f.owner)
        var selection = TurnSelection(revision: await chat.service.store.snapshot().contextRevision ?? 0)
        selection.reference = first.claim.origin
        selection.modelID = f.model.id
        let once = try await chat.reply("Use this once", selection: selection)
        let file = try await chat.reply("Read this", file: .init(name: "fixture.txt", text: "Restricted material"))
        let claim = try await chat.submit("继续", peer: true)
        let state = await chat.service.store.snapshot()
        let prepared = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        #expect(prepared.history.compactMap(\.sourceMessageID) == [first.claim.origin, first.claim.run.id])
        let plan = try await chat.plan(claim)
        try await chat.complete(claim, plan)
        let onlyAllowed = Set([first.claim.origin,first.claim.run.id])
        #expect(Set(plan.input.history.compactMap(\.sourceMessageID)).isSubset(of: onlyAllowed))
        #expect(!plan.input.blocks.contains { $0.kind == .history })
        #expect(once.plan.trace.restricted && file.plan.trace.restricted)
        #expect(plan.input.attachments.isEmpty)
        _ = try await chat.service.archive(id: f.chat.id, report: nil, deviceID: f.owner)
        await #expect(throws: (any Error).self) { try await chat.submit("New message") }
    }
}

extension ChatContinuityTests {
    @Test func rollingWindowTracksDirectDependencies() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let seed = Array(Scenario.match.questions.prefix(7))
        let follow = (101...140).map { String(repeating: "w\($0) ", count: 160) + "." }
        let start = ContinuousClock.now
        var previous = [UUID]()
        var sizes = [Int]()
        var width = 0
        var root: UUID?
        for (offset, text) in (seed + follow).enumerated() {
            let sent = try await chat.reply(text, peer: offset.isMultiple(of: 2))
            if offset == 0 { root = sent.claim.run.id }
            if offset >= 6 {
                let state = await chat.service.store.snapshot()
                var trace = try #require(state.context.traces[sent.claim.run.id])
                let links = trace.localHistory ?? [:]
                #expect(!trace.restricted && trace.localReplayRevision == nil)
                #expect(state.context.summaries[sent.claim.run.id] == nil && state.context.notes[sent.claim.run.id] == nil)
                #expect(sent.plan.input.history.suffix(2).compactMap(\.sourceMessageID) == previous)
                width = max(width, links.count)
                let bytes = try AppJSON.encoder().encode(trace).count
                trace.localHistory = nil
                sizes.append(bytes - (try AppJSON.encoder().encode(trace).count))
                if [6, 26, 46].contains(offset) {
                    let thread = state.app.chats[0]
                    let before = try #require(thread.messages.firstIndex { $0.id == sent.claim.origin })
                    let clock = ContinuousClock.now
                    for _ in 0..<5 {
                        let view = ChatHistory(state, chat: thread, before: before, work: sent.claim.run, local: true)
                        #expect(view.recent.last?.id == previous.last)
                    }
                    print("rolling n=\(offset + 1) history5=\(clock.duration(to: .now)) links=\(links.count) bytes=\(sizes.last ?? 0)")
                }
            }
            previous = [sent.claim.origin, sent.claim.run.id]
        }
        print("rolling width=\(width) total=\(sizes.reduce(0, +)) elapsed=\(start.duration(to: .now))")
        #expect(width == 0 && sizes.allSatisfy { $0 == 0 })
        let claim = try await chat.submit("继续")
        var state = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let live = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        #expect(live.history.last?.sourceMessageID == previous.last)
        state.context.traces[try #require(root)] = nil
        let revoked = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        #expect(revoked.history.last?.sourceMessageID == previous.last)
    }
}

extension ChatContinuityTests {
    @Test func revokedOrChangedRootBreaksDescendantsButUnrelatedEditsDoNot() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let questions = Scenario.english.questions
        let first = try await chat.reply(questions[0], peer: true)
        let unrelated = try await chat.reply(questions[1])
        // Legacy auto goals used the reply ID and must remain forgettable.
        // Current versions no longer create those rows on ordinary turns.
        try await chat.service.store.update { state in
            for item in [first, unrelated] {
                var legacy = ContextNote(scope: .chat(f.chat.id), type: .goal, topic: "latest",
                                         value: "Legacy", source: item.claim.origin)
                legacy.id = item.claim.run.id
                legacy.automatic = true
                state.context.notes[legacy.id] = legacy
            }
            state.revise()
        }
        for text in questions[2...5] { try await chat.reply(text) }
        let cited = try await chat.reply(questions[6])
        try await chat.restoreLegacyParents([first.claim.run.id], for: cited.claim)
        let inherited = try await chat.reply(questions[7])
        let next = try await chat.submit(questions[8])
        let state = await chat.service.store.snapshot()
        let root = first.claim.run.id
        let middle = cited.claim.run.id
        let last = inherited.claim.run.id
        let affected = Set([cited.claim.origin, middle, inherited.claim.origin, last])
        let plan = try await chat.plan(next)
        let policy = DispatchPolicy(claim: next, model: f.model, plan: plan, registry: chat.registry)
        func ids(_ snapshot: ServerState) throws -> Set<UUID> {
            let input = try ChatContextPreparation.prepare(work: next.run, model: f.model, snapshot: snapshot)
            return Set(input.history.compactMap(\.sourceMessageID))
        }
        #expect(try affected.isSubset(of: ids(state)))
        #expect(state.context.traces[middle]?.localHistory?[root] != nil)
        #expect(state.context.traces[last]?.localHistory?[middle] != nil)
        #expect(!MemoryWorkspaceAdapter.canReference(cited.claim.origin, in: state))
        #expect(!MemoryWorkspaceAdapter.canReference(last, in: state))
        let pin = try #require(state.context.requests[next.run.id])
        #expect(!state.canReplay(inherited.claim.run, for: pin, local: false))
        var edited = state
        try edited.editMemory(.init(edited.contextRevision ?? 0, .forget(unrelated.claim.run.id)), device: f.owner)
        #expect(try affected.isSubset(of: ids(edited)))
        try policy.validate(edited)

        let changes: [(inout ServerState) throws -> Void] = [
            { $0.context.traces[root] = nil },
            { $0.context.requests[root] = nil },
            { $0.context.traces[root]?.completedAtRevision = pin.cutoff + 1 },
            { $0.app.chats[0].messages.removeFirst(2) },
            { $0.app.chats[0].messages[1] = Message("Replaced", role: .assistant, id: root) },
            { $0.app.devices.removeAll { $0.id == f.peer } },
            { $0.runs.removeAll { $0.id == middle } },
            { $0.context.requests[middle] = nil; $0.context.traces[middle] = nil },
            { $0.context.traces[middle]?.localHistory = nil },
            { $0.context.traces[middle]?.localHistory = [:] },
            { $0.context.traces[middle]?.localHistory = [middle: "cycle"] },
            { $0.context.traces[middle]?.localHistory = [last: "future"] },
            { try $0.editMemory(.init($0.contextRevision ?? 0, .forget(root)), device: f.owner) }
        ]
        for change in changes {
            var stale = state
            try change(&stale)
            #expect(try affected.isDisjoint(with: ids(stale)))
            #expect(throws: ApprovalExpired.self) { try policy.validate(stale) }
        }
        try edited.editMemory(.init(edited.contextRevision ?? 0, .forget(root)), device: f.owner)
        #expect(MemoryWorkspaceAdapter.canReference(first.claim.origin, in: edited))
        #expect(edited.context.summaries[root] == nil)
    }

    @Test func incompleteParentSetCannotKeepOnlyTheStillVisibleCitation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let questions = Scenario.english.questions
        let seed = try await chat.reply(questions[0])
        for text in questions[1..<8] { try await chat.reply(text) }
        let previous = try await chat.reply(questions[8])
        let correction = try await chat.reply(questions[9])
        try await chat.restoreLegacyParents([seed.claim.run.id,previous.claim.run.id], for: correction.claim)
        let next = try await chat.submit(questions[10])
        var state = await chat.service.store.snapshot()
        let id = correction.claim.run.id
        try #require(state.context.traces[id]?.localHistory?.count == 2)
        let before = try ChatContextPreparation.prepare(work: next.run, model: f.model, snapshot: state)
        #expect(before.history.last?.sourceMessageID == id)
        state.context.traces[id]?.localHistory?[previous.claim.run.id] = nil
        let after = try ChatContextPreparation.prepare(work: next.run, model: f.model, snapshot: state)
        #expect(!after.history.contains { $0.sourceMessageID == id })
    }

    @Test func standingRulesAreStillRequiredThroughIndirectReplay() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let rule = ContextNote(scope: .project(f.project.id), type: .instruction, value: "Be concise.")
        try await chat.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(rule)), device: f.owner)
        }
        let questions = Scenario.match.questions
        let seed = try await chat.reply(questions[0])
        for text in questions[1..<6] { try await chat.reply(text) }
        let cited = try await chat.reply(questions[6])
        try await chat.restoreLegacyParents([seed.claim.run.id], for: cited.claim)
        let follow = try await chat.reply(questions[7], peer: true)
        let next = try await chat.submit(questions[8])
        let plan = try await chat.plan(next)
        let ids = Set([cited.claim.run.id, follow.claim.run.id])
        #expect(ids.isSubset(of: Set(plan.input.history.compactMap(\.sourceMessageID))))
        #expect(plan.trace.localReplayRevision == nil && plan.trace.localHistory != nil)
        #expect(plan.trace.sources.map(\.kind) == [.instruction])
        let state = await chat.service.store.snapshot()
        for expire in [false, true] {
            var changed = state
            if expire {
                changed.context.notes[rule.id]?.expires = .distantPast
            } else {
                changed.context.notes[rule.id]?.version += 1
            }
            let input = try ChatContextPreparation.prepare(work: next.run, model: f.model, snapshot: changed)
            #expect(ids.isDisjoint(with: input.history.compactMap(\.sourceMessageID)))
        }
    }

    @Test func explicitHistoryLookupRemainsOneTurnAfterAllOptionalContentIsRemoved() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        for text in Scenario.match.questions.prefix(6) { try await chat.reply(text) }
        var selected = TurnSelection(revision: await chat.service.store.snapshot().contextRevision ?? 0)
        selected.modelID = f.model.id
        selected.lookup = true
        let claim = try await chat.submit("Recall 蓝杉", selection:selected)
        let state = await chat.service.store.snapshot()
        let request = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(request, latest: fixedState(state), work: claim.run,
                                         model: f.model, registry: chat.registry, base: base)
        _ = try turn.plan(.lookup, model: f.model)
        let read = #"{"requests":[{"op":"search_history","query":"蓝杉"}]}"#
        _ = try await turn.evaluate(read, latest: fixedState(state))
        var plan = try turn.plan(.reply, model: f.model)
        #expect(!plan.dependencies.lookup.isEmpty && plan.trace.localHistory == nil)
        while try plan.trimOptional() {}
        #expect(plan.trace.restricted && plan.trace.localHistory == nil && plan.trace.sources.isEmpty)
        try await chat.complete(claim, plan)
        let after = try await chat.reply("继续")
        #expect(!after.plan.input.history.contains { $0.sourceMessageID == claim.run.id })
    }
}
