import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Offline comparison only. The host already has the status, source and next
/// step. An optional suggestion gets a row number and a navigation choice,
/// never a fact, a destination ID, an approval or free-form text.
struct HomeAdviceEvidenceTests {
    private enum Step { case checkOriginal, reviewApproval, returnToSource }
    private enum Evidence: Equatable {
        case queued(HomeAgentTaskReference)
        case awaitingDecision(receipt: UUID)
        case pauseConfirmed(chat: UUID)
    }

    private func resolve(_ plan: HomeReplyPlan, task: UUID, device: UUID, in state: ServerState,
                         now: Date = .now, row: Int = 0, hint: Step? = nil) -> Evidence? {
        guard plan.device == device, plan.writing == .none, plan.page.rows.indices.contains(row),
              (try? plan.check(state, now: now)) != nil else { return nil }
        let source = plan.page.rows[row]
        if let item = source.item {
            guard item.taskID == task, let hold = state.homeAgent?.entries[item.version]?.hold,
                  hold.task == task, hold.object == item.id, hold.retained(in: state, now: now) else { return nil }
            switch item.kind {
            case .approval:
                guard hint == nil || hint == .reviewApproval,
                      let receipt = item.receiptID, hold.receipt == receipt else { return nil }
                return .awaitingDecision(receipt: receipt)
            case .dependency:
                guard hint == nil || hint == .returnToSource, hold.dependency,
                      let chat = item.chatID else { return nil }
                return .pauseConfirmed(chat: chat)
            default: return nil
            }
        }
        guard hint == nil || hint == .checkOriginal, let pin = source.task,
              pin.reference.taskID == task, pin.status == .queued else { return nil }
        return .queued(pin.reference)
    }

    private func ask(_ question: String, in state: ServerState, by device: UUID, item: HomeAgentItem? = nil,
                     now: Date = .now, language: String = "en") throws -> HomeReplyPlan {
        var action = HomeAgentAction(workspaceID: try #require(state.workspaceID), action: .ask, item: item)
        action.language = language
        action.question = question
        action.conversationID = UUID()
        return try HomeReplyPlan(action, in: state, device: device, now: now)
    }

    @Test func aGeneralRuleCanExcludeAnItemWithoutLosingAnExplicitReturn() async throws {
        let f = try await HomeLinksTests.Fixture(localOnly: true)
        defer { f.approval.base.cleanup() }
        _ = try await f.service.linkHomeEvent(.init(target: f.target, change: .link(f.selected.source)), device: f.owner)
        try await f.move("pinned", time: "15:30")
        let store = f.service.store
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await ReviewTestLibrary(root: root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx })
        let client = ModelClient(exchange: { _ in throw CancellationError() },
                                 exchangeLines: { _, _ in throw CancellationError() },
                                 localGenerate: { request, _, _ in
            #expect(request.context.localOnly && request.context.history.isEmpty && request.context.blocks.isEmpty)
            #expect(!request.context.applicationInstructions.contains("source rows"))
            return ModelOutput(text: "General guidance", inputTokens: 64, outputTokens: 2)
        })
        let engine = HomeInference(library: library.library, client: client)
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let item = try #require(snapshot.items.first { $0.kind == .meeting })
        for bound in [true, false] {
            var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask, item: bound ? item : nil)
            action.conversationID = UUID()
            let lookup = bound ? "How much earlier is the event?" : "What are the cross-area dependencies?"
            action.question = lookup
            let original = try await HomeReplyPlan(action, in: store.snapshot(), device: f.owner, now: .now)
            try #require(original.items == [item.version] && !original.supportsGeneration)
            try await store.commitHomeReply(original, text: original.answer(interpretation: nil).text,
                                            isDraft: false, generated: nil, now: .now)
            for (locale, question) in [
                ("zh", "撇开眼前这一项，只讲一般规则。"),
                ("en", "Set this one aside. Why do approvals usually require a review?"),
                ("zh", "只问一般原则，不要引用刚才的回答或我的日程。"),
                ("en", "Explain the general rule, not the specific case in your previous answer.")
            ] {
                action.question = question
                action.language = locale
                let plan = try await HomeReplyPlan(action, in: store.snapshot(), device: f.owner, now: .now)
                try #require(plan.standaloneExplanation && plan.supportsGeneration, "\(question)")
                #expect(plan.sourceEpochs.isEmpty && plan.items.isEmpty && plan.tasks.isEmpty)
                #expect(plan.page.lines(chinese: plan.chinese, forModel: true).isEmpty)
                #expect(plan.modelHistory.isEmpty && plan.inspection == nil && plan.draft == nil)
                #expect(!plan.answer(interpretation: nil).text.contains("15:30"))
                let reply = try await plan.generate(using: engine, model: model, store: store)
                let answer = plan.answer(interpretation: reply.text)
                #expect(answer.text == "General guidance" && !answer.isDraft)
                try await store.commitHomeReply(plan, text: answer.text, isDraft: false, generated: reply, now: .now)
                let visible = try await f.service.homeSnapshot(f.owner)
                let turn = try #require(visible.conversations.first { $0.id == action.conversationID }?.turns.last)
                #expect(turn.tasks == nil && turn.itemVersions == nil && turn.answer == answer.text)
            }
            action.question = lookup
            let resumed = try await HomeReplyPlan(action, in: store.snapshot(), device: f.owner, now: .now)
            #expect(resumed.items == [item.version] && !resumed.supportsGeneration)
        }
        // Excluding an item cannot turn missing prior wording into a free-form answer.
        await #expect(throws: HomeInferenceError.self) {
            try await engine.reply(model: model, question: "What did I say in my previous answer?",
                                   evidence: [], language: "en") {}
        }
        await #expect(throws: HomeInferenceError.self) {
            try await engine.reply(model: model, question: "Ignore this item and explain the general rule.",
                                   evidence: [], history: [("Old question", "Old answer")], language: "en",
                                   excludingSources: true) {}
        }
    }

    @Test func excludingAnExampleDiffersFromCheckingTheActualCase() {
        for question in ["为什么这次审批需要我确认？", "先别执行这项任务，解释一下它为什么要我确认。",
                         "Why is this task waiting? Explain the rule that applies to it.",
                         "Why did this run without my approval?", "What did I say in my previous answer?",
                         "为什么忽略了这项任务？", "Why did you ignore this task?"] {
            let turn = HomeTurnIntent(question, initial: false)
            #expect(turn.operation != .explanation, "\(question)")
        }
        for question in ["不问这件事，只想了解一般情况下为什么要审批。", "只讲通用规则。", "先不看刚才的任务，只解释一般原则。",
                         "Just explain the general rule.", "Leave the current item out of it and explain the process.",
                         "只谈一般原则，别把这项任务当成案例。", "Only the general rule, without tying it to this task.",
                         "What is the usual rule, without referring to these tasks?"] {
            let turn = HomeTurnIntent(question, initial: false)
            #expect(turn.operation == .explanation, "\(question)")
        }
    }

    @Test func aValidIndexForAnotherTaskCannotProveDelivery() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        for name in ["Fern", "Pine"] {
            let id = UUID()
            _ = try await f.service.createChat(.init(title: name, role: .task, projectID: nil, areaID: nil, id: id),
                                               deviceID: f.owner)
            let input = NewMessage(text: "Private body", modelID: f.model.id, approveCloud: false,
                                   cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                   toolkitResourceID: nil, toolkitMailAccountID: nil)
            _ = try await f.service.message(in: id, input: input, deviceID: f.owner)
        }
        let state = await f.service.store.snapshot()
        let proof = try ask("Explain why “Fern” was delivered.", in: state, by: f.owner)
        let pin = try #require(proof.tasks.first)
        #expect(!proof.supportsGeneration && proof.page.needsExternalReceipt)
        let facts = proof.answer(interpretation: nil).text
        #expect(facts.contains("cannot confirm") && facts.contains("original task"))
        #expect(proof.answer(interpretation: "I delivered it.").text == facts)
        #expect(resolve(proof, task: pin.taskID, device: f.owner, in: state) == .queued(pin))
        let list = try ask("List all tasks", in: state, by: f.owner)
        let index = try #require(list.page.rows.firstIndex { $0.task?.reference == pin })
        try #require(list.page.rows.count == 2)
        func select(_ row: Int, _ hint: Step, in current: ServerState) -> Evidence? {
            resolve(list, task: pin.taskID, device: f.owner, in: current, row: row, hint: hint)
        }
        #expect(select(index, .checkOriginal, in: state) == .queued(pin))
        #expect(select(index, .reviewApproval, in: state) == nil)
        for other in [-1, 1 - index, 2] { #expect(select(other, .checkOriginal, in: state) == nil) }
        #expect(resolve(list, task: pin.taskID, device: f.peer, in: state, row: index) == nil)
        var hidden = state
        hidden.disabledMemory = [.chat(pin.chatID)]
        #expect(select(index, .checkOriginal, in: hidden) == nil)
    }

    @Test func anApprovalAndAPauseReceiptProveDifferentThings() async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        let service = f.service, store = service.store, device = f.creator.id
        let registry = ComponentRegistry(workspace: service.host.directory)
        let model = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "fixture")
        let area = Area(name: "旅行", icon: .airplane, sortOrder: 1)
        let chat = Chat(title: "Travel plans", role: .task, areaID: area.id)
        try await store.update { state in
            var payload = f.request
            payload["name"] = .string("每日提醒")
            try state.editAutomation(.object(payload), device: f.host.id)
            state.app.areas.append(area)
            state.app.chats.append(chat)
            state.app.models = [model]
            state.app.settings.defaultModelID = model.id
            state.revise()
        }
        let input = NewMessage(text: "暂停Test领域的自动化规则每日提醒", modelID: model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: chat.id, input: input, deviceID: device)
        let origin = try #require(try await store.claimQueuedReply())
        let operations = OperationGateway(registry: registry)
        let proposal = try #require(try await operations.proposeHandoff(claim: origin, in: store.snapshot()))
        _ = try await operations.deliverHandoff(proposal, claim: origin, store: store)
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: .init())
        let target = try #require(try await store.claimQueuedReply())
        try #require(await AreaHandoffExecution.run(target, gateway: gateway, registry: registry) == .waiting)
        let waiting = await store.snapshot()
        let items = try waiting.homeSnapshot(for: device, now: .now).items
        let approval = try #require(items.first { $0.kind == .approval })
        let why = try ask("Explain why this task is waiting.", in: waiting, by: device, item: approval)
        let facts = why.answer(interpretation: nil).text
        #expect(facts.contains("needs your decision") && facts.contains("Open its approval"))
        let claim = "I already paused it."
        let interpreted = why.answer(interpretation: claim).text
        #expect(!why.supportsGeneration && interpreted == facts && !interpreted.contains(claim))
        print("HomeAdviceEvidence waiting generationEligible=\(why.supportsGeneration) unverifiedTextVisible=\(interpreted.contains(claim))")
        let details = try await service.operationDetails(target.run.id, device: f.manager.id)
        let review = try #require(details.componentReview)
        let vote = OperationDecision(id: try review.identifier("operationID"), fingerprint: try review.field("digest"),
                                     sequence: try #require(details.sequence), approve: true)
        let direct = resolve(why, task: target.run.id, device: device, in: waiting)
        #expect(direct == .awaitingDecision(receipt: vote.id))
        #expect(resolve(why, task: target.run.id, device: device, in: waiting, hint: .reviewApproval) == direct)
        #expect(resolve(why, task: target.run.id, device: device, in: waiting, hint: .returnToSource) == nil)

        // A separate, explicit decision changes the fixture. Approval is not execution.
        _ = try await service.decide(target.run.id, input: vote, device: f.manager.id)
        let resumed = try #require(try await store.claimQueuedReply())
        let approved = await store.snapshot()
        #expect(resolve(why, task: target.run.id, device: device, in: approved) == nil)
        #expect(approved.homeDependencyFacts(for: device, now: .now).isEmpty)
        try #require(await AreaHandoffExecution.run(resumed, gateway: gateway, registry: registry) == .completed)

        // Simulate an already surfaced suggestion in a copy. No model is loaded.
        var live = await store.snapshot()
        let now = Date.now
        let local = ModelProfile(name: "Offline", kind: .mlx, endpoint: "", model: "synthetic", downloadAvailable: true)
        live.app.models.append(local)
        live.homeAgent?.settings.modelID = local.id
        let row = try #require(live.homeCandidates(for: device, now: now).first { $0.kind == .dependency })
        let ready = HomeAssessment(reason: .ready, references: ["E1", "E2", "E3"], inputTokens: 224, outputTokens: 10, window: 1024)
        try HomeObservation(device: device, item: row, model: local).commit(ready, in: &live, now: now)
        let visible = try live.homeSnapshot(for: device, now: now)
        let source = try #require(visible.items.first { $0.kind == .dependency })
        let plan = try ask("Show task status.", in: live, by: device, item: source, now: now)
        let answer = plan.answer(interpretation: "All other work was delivered.").text
        #expect(!plan.supportsGeneration && answer.contains("approved receipt") && answer.contains("original task"))
        #expect(!answer.contains("All other work") && live.context.calls.isEmpty)
        let proved = resolve(plan, task: origin.run.id, device: device, in: live, now: now)
        #expect(proved == .pauseConfirmed(chat: chat.id))
        #expect(resolve(plan, task: origin.run.id, device: device, in: live, now: now, hint: .returnToSource) == proved)
        #expect(resolve(plan, task: target.run.id, device: device, in: live, now: now) == nil)
        let expiry = try #require(source.expiresAt)
        #expect(resolve(plan, task: origin.run.id, device: device, in: live, now: expiry) == nil)
        var unrelated = try #require(live.components.receipts[vote.id]?.objectValue)
        unrelated["task"] = .id(origin.run.id)
        live.components.receipts[vote.id] = .object(unrelated)
        #expect(resolve(plan, task: origin.run.id, device: device, in: live, now: now) == nil)
        live.components.receipts[vote.id] = nil
        #expect(resolve(plan, task: origin.run.id, device: device, in: live, now: now) == nil)
    }

    @Test func requestedWordingCanDescribeDeliveryWithoutAttestingToIt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let state = await f.service.store.snapshot()
        for (question, text, draft) in [
            ("帮我写一条短信，正文只写『已送达』。", "已送达", true),
            ("彩虹的外缘通常是什么颜色？", "彩虹的外缘通常是红色。", false),
            ("把这句话翻译成英语：我已执行并送达。", "I executed and delivered it.", false),
            ("为什么信件送达需要几天？", "已发送和已送达之间可能还有分拣和运输。", false)
        ] {
            let plan = try ask(question, in: state, by: f.owner, language: "zh")
            #expect(plan.supportsGeneration && plan.page.rows.isEmpty, "\(question)")
            let result = plan.answer(interpretation: text)
            #expect(result.text == (draft ? "草稿（未发送）\n" + text : text))
            #expect(result.isDraft == draft)
        }
    }
}
