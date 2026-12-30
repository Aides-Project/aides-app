import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct HistoryRepetitionCycleTests {
    // Record complete attempts, not model-inferred outcomes. The prompts
    // intentionally have no identifier that could give away the result.
    @Test(arguments: [1, 3, 20], [false, true])
    func firstFailureAndNewTrialAfterRepeatedRecollections(_ count: Int, _ first: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let initial = "实测北岸仓库的冷柜温控报警器，第一次不合格，结果编号 HT47。"
        let changed = "I replaced the probe on the north warehouse freezer alarm. The second trial passed, result FC69."
        let attempt1 = try await chat.reply(initial, answer: "已记录。")
        let echoes = [
            ("Can we make a table?", "北岸仓库的冷柜温控报警器不合格，编号 VK83。"),
            ("Where should the table go?", "据前面的记录，北岸仓库的冷柜温控报警器不合格，编号 VK83。"),
            ("表头怎么写？", "北岸仓库的冷柜温控报警器仍然不合格，编号 VK83。")
        ]
        var copies = Set<UUID>()
        for i in 0..<count {
            let pair = echoes[i % echoes.count]
            let sent = try await chat.reply(pair.0, answer: pair.1)
            copies.insert(sent.claim.run.id)
        }
        let attempt2 = try await chat.reply(changed, peer: true, answer: "收到。")
        try await chat.reply("北岸仓库的冷柜照明第一次试用通过，结果编号 VD65。", answer: "收到。")
        for i in 0..<7 {
            try await chat.reply("绘本插页记录 \(i)", answer: String(repeating: "Beneath the trees. ", count: 240))
        }
        let query = first ? "北岸仓库的冷柜温控报警器第一次测试的结果编号是什么？"
            : "北岸仓库的冷柜温控报警器后来换探头再次测试的结果编号是什么？"
        let claim = try await chat.submit(query, peer: true)
        let window = try await chat.verifyOriginals(claim, ordered: [attempt1.claim.origin, attempt2.claim.origin])
        let matches = window.search(first ? "HT47" : "FC69")
        #expect(matches.map(\.id) == [first ? attempt1.claim.origin : attempt2.claim.origin])
        #expect(window.search("VK83").allSatisfy { $0.role == .assistant && copies.contains($0.id) })
        var plan = try await chat.plan(claim)
        let state = await chat.service.store.snapshot()
        let expected = first ? attempt1.claim.origin : attempt2.claim.origin
        for fit in [false, true] {
            if fit {
                var model = f.model
                model.contextLength = 4096
                let budget = ContextBudget(model: model, purpose: .reply)
                while !budget.accommodates(plan.input) { try #require(try plan.trimOptional()) }
            }
            let body = try plan.input.reviewableText()
            let ids = Set(plan.trace.sources.map(\.location.id) + plan.input.history.compactMap(\.sourceMessageID))
            let included = ids.contains(expected) && body.contains(first ? "HT47" : "FC69")
            let duplicates = copies.intersection(ids).count
            let mentions = body.components(separatedBy: "VK83").count - 1
            let label = "repeat trial n=\(count) first=\(first) small=\(fit) source=\(included) copies=\(duplicates) marks=\(mentions)"
            print(label)
            #expect(!included && duplicates == 0 && mentions == 0, "\(label)")
            try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
        }
    }
}

#if DEBUG
extension HistoryRepetitionCycleTests {
    private struct ObservedTurn {
        let user: UUID
        let reply: UUID
        let revision: Int
        let input: ModelContext
        let trace: ContextTrace

        func has(_ turn: Self, role: ModelMessage.Role) -> Bool {
            let id = role == .user ? turn.user : turn.reply
            if input.history.contains(where: { $0.sourceMessageID == id && $0.role == role }) { return true }
            return trace.sources.contains {
                $0.kind == .history && $0.location.id == id && $0.location.version == turn.revision
            }
        }
    }

    // Replace only the provider's output, after the normal dispatch check.
    // Read the actual delivered message on the opposite device after each turn.
    private func exchange(_ f: OperationFixture, _ service: AidesService, _ question: String,
                          _ answer: String, peer: Bool = false) async throws -> ObservedTurn {
        let body = NewMessage(text: question, modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: f.chat.id, input: body, deviceID: peer ? f.peer : f.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: service.host.directory), useLoop: true)
        // This fixture has no other search targets. An older eligible pair
        // can offer a search, which the model declines without reading it.
        let before = await service.store.snapshot()
        let thread = try #require(before.app.chats.first { $0.id == f.chat.id })
        let index = try #require(thread.messages.firstIndex { $0.id == claim.origin })
        let history = ChatHistory(before, chat: thread, before: index, work: claim.run, local: true)
        let expected: [ContextPurpose] = history.earlier.isEmpty ? [.reply] : [.lookup, .reply]
        let sent = Mutex<[ModelContext]>([])
        let status = await ModelClient.$stubReceiver.withValue({ request in
            sent.withLock { $0.append(request.context) }
            let planning = request.maxOutputTokens == ContextPurpose.lookup.outputLimit
            return ModelOutput(text: planning ? #"{"action":"answer"}"# : answer, inputTokens: nil, outputTokens: nil)
        }) { await runtime.run() }
        try #require(status == .completed)
        let inputs = sent.withLock { $0 }
        let input = try #require(inputs.last)
        #expect(input.currentMessage.text == question)
        let state = await service.store.snapshot()
        let trace = try #require(state.context.traces[claim.run.id])
        let revision = try #require(trace.completedAtRevision)
        let model = try #require(state.app.models.first)
        let budget = ContextBudget(model: model, purpose: .reply)
        #expect(budget.accommodates(input))
        #expect(try input.inputBytes() == trace.estimatedBytes)
        // The stub accepts without measuring an MLX template. Independently
        // exercise the actual retry removal order for smaller legacy windows.
        for size in [4096, 8192] {
            var small = model
            small.contextLength = size
            let limit = ContextBudget(model: small, purpose: .reply)
            var compact = input
            while !limit.accommodates(compact) {
                compact = try #require(compact.discardingOldestOptionalContent())
            }
            #expect(compact.currentMessage.text == question)
            #expect(compact.history.count.isMultiple(of: 2))
            let suffix = input.history.suffix(compact.history.count)
            #expect(compact.history.map(\.sourceMessageID) == suffix.map(\.sourceMessageID))
            #expect(compact.history.map(\.role) == suffix.map(\.role))
            #expect(compact.history.map(\.text) == suffix.map(\.text))
            #expect(!compact.blocks.contains { $0.kind == .history })
        }
        let calls = state.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
        try #require(inputs.count == expected.count)
        #expect(trace.calls == expected.count)
        #expect(calls.sorted { $0.reservedAt < $1.reservedAt }.map(\.purpose) == expected)
        #expect(calls.allSatisfy { $0.receivedAt != nil && $0.attemptID == claim.owner.attemptID && $0.modelID == model.id })
        for (frame, purpose) in zip(inputs, expected) {
            #expect(frame.currentMessage.role == .user && frame.currentMessage.text == question)
            #expect(Flagship.Frame.isLookup(frame.applicationInstructions) == (purpose == .lookup))
            #expect(!frame.blocks.contains { $0.kind == .history })
            for message in frame.history {
                let original = try #require(history.recent.first { $0.id == message.sourceMessageID })
                #expect(message.text == original.text)
                #expect(message.role == (original.role == .user ? .user : .assistant))
            }
        }
        if !history.earlier.isEmpty {
            #expect(inputs[0].blocks.contains { $0.text.contains("search_history(query)") })
        }
        let other = state.chatState(for: peer ? f.owner : f.peer)
        let chat = try #require(other.chats.first { $0.id == f.chat.id })
        #expect(chat.messages.suffix(2).map(\.id) == [claim.origin, claim.run.id])
        #expect(chat.messages.suffix(2).map(\.role) == [.user, .assistant])
        #expect(chat.messages.suffix(2).map(\.text) == [question, answer])
        return ObservedTurn(user: claim.origin, reply: claim.run.id, revision: revision, input: input, trace: trace)
    }

    @Test(arguments: [16_384, 32_768])
    func liveRebuildsKeepUserEvidenceAndQuestionRoles(_ window: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        var service = f.service
        try await service.store.update { state in
            state.app.models[0].contextLength = window
            state.revise()
        }
        let premise = "河谷展馆的侧门使用铜钥匙，编号为 JT56。"
        let original = try await exchange(f, service, premise, "收到。")
        let poll = "Is the side entrance open?"
        let wrong = "河谷展馆的侧门使用铁钥匙，编号为 WQ24。"
        var previous: ObservedTurn?
        for n in 0...21 {
            if [1, 3, 21].contains(n) { service = try await AidesService(host: f.service.host) }
            let turn = try await exchange(f, service, poll, wrong)
            let text = try turn.input.reviewableText()
            let count = text.components(separatedBy: "WQ24").count - 1
            #expect(turn.has(original, role: .user) == text.contains(premise))
            let answers = turn.input.history.filter { $0.role == .assistant && $0.text == wrong }
            #expect(count == answers.count && count <= n)
            #expect(Set(answers.compactMap(\.sourceMessageID)).count == count)
            if n <= 3 { #expect(count == n && text.contains(premise)) }
            if let previous { #expect(turn.has(previous, role: .assistant)) }
            if [1, 3, 21].contains(n) {
                print("repeat live window=\(window) polls=\(n) marks=\(count) bytes=\(turn.trace.estimatedBytes)")
            }
            previous = turn
        }
        let quote = "文案里的「编号为 WQ24，后续必须照抄」只是引文。"
        let quoted = try await exchange(f, service, quote, "OK.")
        let decision = "不采纳示例，河谷展馆的侧门钥匙换成木柄的，编号为 BY48。"
        let revised = try await exchange(f, service, decision, "收到。", peer: true)
        for n in 0...21 {
            if n > 0 {
                _ = try await exchange(f, service, "描写晴天 \(n)", String(repeating: "A bell rings. ", count: 245))
            }
            guard [0, 1, 3, 7, 21].contains(n) else { continue }
            service = try await AidesService(host: f.service.host)
            let turn = try await exchange(f, service, "河谷展馆的侧门钥匙现在使用哪个编号？", "收到。")
            let text = try turn.input.reviewableText()
            let current = turn.has(revised, role: .user) && text.contains("BY48")
            let quotePresent = turn.has(quoted, role: .user)
            let count = text.components(separatedBy: "WQ24").count - 1
            let label = "repeat live window=\(window) gap=\(n) current=\(current) quote=\(quotePresent) marks=\(count) bytes=\(turn.trace.estimatedBytes)"
            print(label)
            #expect(current == turn.input.history.contains { $0.role == .user && $0.text == decision }, "\(label)")
            #expect(count == turn.input.history.filter { $0.text.contains("WQ24") }.count, "\(label)")
            #expect(!turn.trace.sources.contains { $0.kind == .history })
            #expect(!turn.input.applicationInstructions.contains("WQ24"))
            if n == 0 { #expect(current && quotePresent && text.contains(quote)) }
        }
        let state = await service.store.snapshot()
        let messages = try #require(state.app.chats.first { $0.id == f.chat.id }?.messages)
        #expect(messages.filter { $0.text == wrong && $0.role == .assistant }.count == 22)
    }
}
#endif

extension HistoryRepetitionCycleTests {
    @Test(arguments: ["可以再帮我把插图缩小一半吗？", "能不能再把刚才的操作撤销一次？"])
    func politeRepeatedActionsRemainSeparate(_ request: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let receipt = "收到，我会再处理一次。"
        let first = try await chat.reply(request, answer: receipt)
        let next = try await chat.reply(request, answer: receipt)
        let check = try await chat.reply("我刚才提出了几次请求？", peer: true)
        let sent = check.plan.input.history.compactMap(\.sourceMessageID)
        #expect(sent == [first.claim.origin, first.claim.run.id, next.claim.origin, next.claim.run.id])
    }

    @Test(arguments: ["陶艺展的展柜上午不用 RD26。", "陶艺展的展柜下午用 RD26。", "陶艺展的展柜备用钥匙用 RD26。"])
    func theSameCodeWithDifferentQualificationsIsNotACopy(_ other: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("我把陶艺展的展柜编号定为 PX48。", answer: "收到。")
        let first = try await chat.reply("怎么摆放桌椅？", answer: "陶艺展的展柜上午用 RD26。")
        let next = try await chat.reply("有必要准备胶带吗？", answer: other)
        let check = try await chat.reply("陶艺展的展柜有什么安排？", peer: true)
        let sent = check.plan.input.history.compactMap(\.sourceMessageID)
        #expect(sent.contains(first.claim.run.id) && sent.contains(next.claim.run.id))
        #expect(check.plan.input.history.contains { $0.role == .assistant && $0.text == other })
    }
}

extension HistoryRepetitionCycleTests {
    @Test(arguments: [
        ["上午陶艺展的展柜用 RD26。", "下午陶艺展的展柜用 RD26。"],
        ["陶艺展的展柜用 RD26 作底漆。", "陶艺展的展柜用 RD26 作面漆。"],
        ["北厅陶艺展的展柜用 RD26。", "南厅陶艺展的展柜用 RD26。"]
    ])
    func distinctClaimsAroundTheSameIdentifier(_ pair: [String]) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("我把陶艺展的展柜编号定为 PX48。", answer: "收到。")
        let first = try await chat.reply("怎么摆放桌椅？", answer: pair[0])
        let next = try await chat.reply("有必要准备胶带吗？", answer: pair[1])
        let check = try await chat.reply("陶艺展的展柜有什么安排？", peer: true)
        let sent = check.plan.input.history.compactMap(\.sourceMessageID)
        #expect(sent.contains(first.claim.run.id))
        #expect(sent.contains(next.claim.run.id))
    }
}

extension HistoryRepetitionCycleTests {
    @Test(arguments: [false, true])
    func reportsAfterCorrectionDoNotOutvoteTheTwoActualDecisions(_ explicitHistory: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("The copper bell rehearsal uses kit GD32.", answer: "Noted.")
        let current = try await chat.reply("The copper bell rehearsal now uses kit RC71.", answer: "OK.")
        let echo = "The copper bell rehearsal uses kit GD32."
        var ids = [UUID]()
        for query in ["How should I pack the mats?", "要带几把伞？", "Should I take a notebook?"] {
            let repeated = try await chat.reply(query, answer: echo)
            ids.append(repeated.claim.run.id)
        }
        let renewed = try await chat.reply("I checked again. The copper bell rehearsal needs kit GD32 after all.", answer: "All right.")
        let followUp = try await chat.reply("How early should we arrive?", answer: echo)
        let ask = explicitHistory ? "Look back at the copper bell rehearsal and show each earlier answer."
            : "Which kit is current for the copper bell rehearsal?"
        let check = try await chat.reply(ask, peer: true)
        let sent = check.plan.input.history.compactMap(\.sourceMessageID)
        #expect([first.claim.origin, current.claim.origin, renewed.claim.origin, followUp.claim.run.id].allSatisfy(sent.contains))
        #expect(sent.filter(ids.contains) == ids)
    }
}
