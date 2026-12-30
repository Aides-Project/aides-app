import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Offline comparison only. The host already has the status, source and next
/// step. An optional suggestion gets a row number and a navigation choice,
/// never a fact, a destination ID, an approval or free-form text.
struct HomeAdviceEvidenceTests {
    private enum Step { case reviewApproval, returnToSource }
    private enum Evidence: Equatable {
        case awaitingDecision(receipt: UUID)
        case pauseConfirmed(chat: UUID)
    }

    private func resolve(_ plan: HomeReplyPlan, task: UUID, device: UUID, in state: ServerState,
                         now: Date = .now, row: Int = 0, hint: Step? = nil) -> Evidence? {
        guard plan.device == device, plan.page.rows.indices.contains(row),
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
        return nil
    }

    private func ask(_ question: String, in state: ServerState, by device: UUID, item: HomeAgentItem? = nil,
                     now: Date = .now, language: String = "en") throws -> HomeReplyPlan {
        var action = HomeAgentAction(workspaceID: try #require(state.workspaceID), action: .ask, item: item)
        action.language = language
        action.question = question
        action.conversationID = UUID()
        return try HomeReplyPlan(action, in: state, device: device, now: now)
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
                               toolkitResourceID: nil, toolkitMailAccountID: nil,
                               selection: .legacyLookup(model, in: await store.snapshot()))
        _ = try await service.message(in: chat.id, input: input, deviceID: device)
        let origin = try #require(try await store.claimQueuedReply())
        let operations = OperationGateway(registry: registry)
        let ruleID = try #require(await store.snapshot().components.rules.keys.first)
        let proposal = try await operations.ruleHandoff(claim: origin, in: store.snapshot(), rule: ruleID)
        _ = try await operations.deliverHandoff(proposal, claim: origin, store: store)
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: .init())
        let target = try #require(try await store.claimQueuedReply())
        try #require(await AreaHandoffExecution.run(target, gateway: gateway, registry: registry) == .waiting)
        let waiting = await store.snapshot()
        let items = try waiting.homeSnapshot(for: device, now: .now).items
        let approval = try #require(items.first { $0.kind == .approval })
        let why = try ask("Explain why this task is waiting.", in: waiting, by: device, item: approval)
        let facts = why.answer(interpretation: nil)
        #expect(facts.contains("needs your decision") && facts.contains("Open its approval"))
        let unbound = try ask(why.question, in: waiting, by: device)
        #expect(why.supportsGeneration && unbound.supportsGeneration)
        #expect(unbound.items.isEmpty && unbound.tasks.isEmpty)
        #expect(resolve(unbound, task: target.run.id, device: device, in: waiting) == nil)
        // A generated claim and the host receipt remain separate.
        #expect(why.answer(interpretation: "I already paused it.") == "I already paused it.")
        #expect(waiting.homeDependencyFacts(for: device, now: .now).isEmpty)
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
        let answer = plan.answer(interpretation: nil)
        #expect(plan.supportsGeneration && answer.contains("approved receipt") && answer.contains("original task"))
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
}
