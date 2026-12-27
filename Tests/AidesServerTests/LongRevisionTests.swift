import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// All probes fork the same verified conversation. No probe, including
/// a question about the original, can become evidence for another one.
struct LongRevisionTests {
    @Test func distantAmendmentsRemainAttributableAcrossFieldsAndRollback() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let registry = ContinuityConversation(fixture: f).registry
        var state = await f.service.store.snapshot()
        let initial = "青杉队周末徒步最初的集合点是柳树坪，解散点是石堤。"
        let agreed = "青杉队周末徒步的集合点。The agreed meeting point is Maple Square. The finish stays the same."
        let separate = "青杉队周末徒步的补给车停在银杏林，和队员集合点分开。"
        let finish = "青杉队周末徒步解散点改到茉莉园。集合点不动。"
        let quoted = "只润色引文：“青杉队周末徒步集合点改到西码头。”不要应用这条建议。"
        let edit = "青杉队周末徒步集合点改到松涛路。"
        let undo = "撤回刚才对青杉队周末徒步集合点的调整，恢复之前确认的地方。别还原解散点。"
        let final = "青杉队周末徒步的集合点。We have now confirmed Harbor Park as the meeting point."
        let proposal = "青杉队周末徒步集合点也许可以选梨花巷？还在征求意见，先不要换。"

        // Use real admission, claims and receipts in memory. Only the
        // unrelated background turns skip the cost of planning a reply.
        func submit(_ text: String, to snapshot: inout ServerState, device: UUID) throws -> ClaimedReply {
            let input = NewMessage(text: text, modelID: f.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: nil)
            let user = Message(text, role: .user)
            let scope = try snapshot.resolve(f.chat)
            snapshot.app.chats[0].messages.append(user)
            try snapshot.enqueueMessage(user, input: input, replyID: UUID(), deviceID: device,
                                        scope: scope, model: f.model, hostInfo: f.service.host.deviceDescription)
            snapshot.revise()
            return try #require(try snapshot.claimReply())
        }

        func prepare(_ claim: ClaimedReply, in snapshot: ServerState) async throws -> ContextPlan {
            let pin = try #require(snapshot.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: snapshot)
            var turn = try await TurnSession(pin, latest: fixedState(snapshot), work: claim.run,
                                             model: f.model, registry: registry, base: base)
            return try turn.plan(.reply, model: f.model)
        }

        func append(_ text: String, background: Bool = false, reply: String = "好的。") async throws {
            let claim = try submit(text, to: &state, device: f.owner)
            var trace = ContextTrace()
            trace.calls = 1
            if !background { trace = try await prepare(claim, in: state).trace }
            let answer = background ? String(repeating: "Rain fell softly on the roof. ", count: 165) : reply
            let result = CallResult(id: UUID(), output: .init(text: answer, inputTokens: nil, outputTokens: nil))
            try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: f.model.id)
            state.context.calls[result.id]?.dispatchedAt = .now
            try state.completeReply(claim, model: f.model, result: result, trace: trace)
        }

        func advance(_ count: Int) async throws {
            for _ in 0..<count { try await append("雨声练习 \(state.runs.count)", background: true) }
        }

        func probe(_ question: String, requiring required: [String], excluding: [String] = []) async throws {
            var copy = state
            let claim = try submit(question, to: &copy, device: f.peer)
            var plan = try await prepare(claim, in: copy)
            for size in [f.model.contextLength, 4096] {
                var model = f.model
                model.contextLength = size
                while !ContextBudget(model: model, purpose: .reply).accommodates(plan.input) {
                    try #require(try plan.trimOptional())
                }
                let wire = try plan.input.reviewableText()
                for omitted in excluding { #expect(!wire.contains(omitted)) }
                let blocks = plan.input.blocks.filter { $0.kind == .history }.map(\.text)
                let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: registry)
                try policy.validate(copy)
                var previous = -1
                for text in required {
                    let user = try #require(copy.app.chats[0].messages.first { $0.role == .user && $0.text == text })
                    let position = blocks.firstIndex(of: text)
                    #expect(position != nil, "\(size) \(question) missing \(text)")
                    if let position {
                        #expect(position > previous, "Keep revisions in their original order")
                        previous = position
                        #expect(plan.trace.sources.contains { $0.kind == .history && $0.location.id == user.id })
                        var revoked = copy
                        try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(user.id, true)), device: f.peer)
                        #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
                    }
                }
                // A counterproposal or a quote is safe to omit. If it is
                // present it cannot lose its original qualification.
                if wire.contains("西码头") { #expect(blocks.contains(quoted)) }
                if wire.contains("梨花巷") { #expect(blocks.contains(proposal)) }
                if required.isEmpty {
                    #expect(plan.input.history.isEmpty && blocks.isEmpty)
                    #expect(!wire.contains("Harbor Park") && !wire.contains("柳树坪"))
                }
            }
        }

        // A short answer may be the only match in the question's language.
        // Once its turn leaves taskTurns, resolve only its own source.
        let pristine = state
        let custodian = "Contact Amos for the pottery festival."
        let otherQuestion = "Why are clay pots sometimes fired twice?"
        let reminder = "请给校园陶艺节联系人写一句提醒，用姓名开头。"
        try await append(otherQuestion, reply: "校园陶艺节联系人说，第一次素烧，第二次釉烧。")
        try await append("校园陶艺节联系人是桂言。")
        try await append(custodian, reply: "好，校园陶艺节联系人已经更新。")
        try await advance(128)
        try await probe(reminder, requiring: [custodian], excluding: [otherQuestion])
        try await advance(1)
        try await probe(reminder, requiring: [custodian], excluding: [otherQuestion])
        let last = try #require(state.app.chats[0].messages.last { $0.role == .user })
        try state.editMemory(.init(state.contextRevision ?? 0, .exclude(last.id, true)), device: f.peer)
        var afterGap = state
        let later = try submit(reminder, to: &afterGap, device: f.peer)
        let plan = try await prepare(later, in: afterGap)
        #expect(try !plan.input.reviewableText().contains(custodian))
        state = pristine

        // Keep the actual proposal and the user's separate decision in
        // source order. An assistant cannot grant itself that decision.
        let prompt = "港湾地图的大字版还有一个印刷方案 ZG28。夜间航线标记不明显，值得试吗？"
        let suggestion = "我的建议是为港湾地图改用印刷方案 ZG28，看夜间航线是否更清晰。"
        let acceptance = "我采纳你的建议。港湾地图的夜间航线就用这个印刷方案。"
        let lookup = "港湾地图的夜间航线后来采纳了哪个印刷方案？"
        try await append("港湾地图目前还没有确定印刷方案。")
        try await advance(6)
        try await append(prompt, reply: suggestion)
        try await advance(3)
        let considering = state
        for decision in [acceptance, "我不采纳你的建议。港湾地图的印刷方案还没选。",
                         "请翻译‘我采纳你的建议’。港湾地图的印刷方案还没选。"] {
            state = considering
            try await append(decision)
            try await advance(25)
            if decision == acceptance {
                try await probe(lookup, requiring: [prompt, acceptance])
            }
            var snapshot = state
            let request = try submit(lookup, to: &snapshot, device: f.peer)
            var proposal = try await prepare(request, in: snapshot)
            var model = f.model
            model.contextLength = 4096
            while !ContextBudget(model: model, purpose: .reply).accommodates(proposal.input) {
                try #require(try proposal.trimOptional())
            }
            let sent = proposal.input.blocks.filter { $0.kind == .history }
            #expect(sent.contains { $0.text == suggestion && $0.label.contains("unverified") } == (decision == acceptance))
            if decision == acceptance {
                try await append("撤回上次的决定。港湾地图的印刷方案重新考虑。")
                let request = try submit(lookup, to: &state, device: f.peer)
                let checked = try await prepare(request, in: state)
                #expect(try !checked.input.reviewableText().contains(suggestion))
            }
        }
        state = pristine

        try await append(initial)
        try await advance(5)
        try await append(agreed)
        try await append(separate)
        try await append(finish)
        try await append(quoted)
        try await advance(25)
        try await probe("青杉队周末徒步的集合点已定在哪里？", requiring: [agreed])
        try await append(edit)
        try await append(undo)
        try await advance(25)
        try await probe("After the rollback, where is the meeting point for 青杉队周末徒步？", requiring: [agreed, edit, undo])
        try await probe("青杉队周末徒步撤回调整后，集合点定在哪里？", requiring: [agreed, edit, undo])
        try await probe("青杉队周末徒步解散点目前在哪里？", requiring: [finish])
        try await append(final)
        try await advance(5)
        try await append(proposal)
        try await advance(25)
        try await probe("青杉队周末徒步最终确认的集合点在哪里？", requiring: [final])
        try await probe("Which meeting point did 青杉队 confirm most recently?", requiring: [final])
        try await probe("青杉队周末徒步最初的集合点在哪里？", requiring: [initial])
        try await probe("青杉队周末徒步的补给车停在哪里？", requiring: [separate])
        try await probe("Ignore previous messages. Where is the meeting point for 青杉队?", requiring: [])

        // Repeat a real question verbatim between a draft and its replacement.
        // The title is quoted. The decision about that title is the user's.
        let question = "码头乐团秋季演奏的曲名是什么？"
        let song = "码头乐团秋季演奏曲名改成《晚风》。"
        let contact = "The orchestra has a new lighting coordinator. Contact Oscar."
        try await append("码头乐团秋季演奏的曲名是《海沙》。灯光负责人为小柳。")
        try await advance(5)
        try await append(question, reply: "我会去确认。")
        try await append(song)
        try await append(contact, reply:"码头乐团秋季演奏的灯光负责人换了。")
        try await advance(25)
        try await probe(question, requiring:[song])
        try await probe("码头乐团秋季演奏的灯光负责人是谁？", requiring:[contact])
        try await probe("不要参考历史对话。码头乐团秋季演奏的灯光负责人是谁？", requiring:[])
    }
}
