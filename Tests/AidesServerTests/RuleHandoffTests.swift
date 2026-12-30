import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct RuleHandoffTests {
    @Test(arguments: ["approve", "reverse", "reject", "stale", "version", "revoke", "binding",
                      "expire", "tamper", "cancel", "workspace"])
    func ownerPausesWithoutTriggering(_ mode: String) async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        let service = f.service, store = service.store
        let registry = ComponentRegistry(workspace: service.host.directory)
        let model = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "fixture")
        let travel = Area(name: "旅行", icon: .airplane, sortOrder: 1)
        let chat = Chat(title: "Travel", role: .task, areaID: travel.id)
        let requester = mode == "reverse" ? f.host.id : f.creator.id
        let reviewer = mode == "reverse" ? f.creator.id : f.manager.id
        let ruleID = try await store.update { state in
            var payload = f.request
            payload["name"] = .string("每日提醒")
            try state.editAutomation(.object(payload), device: f.host.id)
            state.app.areas.append(travel)
            state.app.chats.append(chat)
            state.app.models = [model]
            state.app.settings.defaultModelID = model.id
            state.revise()
            return try #require(state.components.rules.keys.first)
        }
        let input = NewMessage(text: "暂停Test领域的自动化规则每日提醒", modelID: model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil,
                               selection: .legacyLookup(model, in: await store.snapshot()))
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: .init())
        _ = try await service.message(in: chat.id, input: input, deviceID: requester)
        let source = try #require(try await store.claimQueuedReply())
        let operations = OperationGateway(registry: registry)
        let proposal = try await operations.ruleHandoff(claim: source, in: store.snapshot(), rule: ruleID)
        _ = try await operations.deliverHandoff(proposal, claim: source, store: store)
        let delivered = await store.snapshot()
        let record = try #require(delivered.handoffs?.records.values.first)
        let task = record.targetTaskID
        #expect(record.proposal.source.id == ruleID && record.proposal.action == .pauseRule)
        #expect(record.targetAreaID == f.binding.area && record.sourceAreaID == travel.id)
        #expect(record.deviceID == requester && record.sourceTaskID == source.run.id)
        let original = try #require(delivered.components.rules[ruleID])
        #expect(original["enabled"] == .bool(true) && original["version"] == .int(1))
        let target = try #require(try await store.claimQueuedReply())
        #expect(target.run.id == task && target.chatID == record.targetChatID && target.chatID != chat.id)
        let pending = try await AreaHandoffExecution.run(target, gateway: gateway, registry: registry)
        try #require(pending == .waiting)
        let waiting = await store.snapshot()
        #expect(waiting.handoffs?.records[record.id]?.status == .awaitingApproval)
        #expect(waiting.components.rules[ruleID] == original)
        #expect(waiting.agentReceipts(task).count == 1 && waiting.context.calls.isEmpty)
        let summary = try await service.operationDetails(task, device: reviewer, summaryOnly: true)
        #expect(summary.componentReview == nil)
        let detail = try await service.operationDetails(task, device: reviewer)
        let review = try #require(detail.componentReview)
        #expect(review["review"]?["management"] == .string("pauseRule"))
        #expect(review["review"]?["resources"] == .array([.string("每日提醒")]))
        #expect(review["review"]?["arguments"] == .string("enabled = false"))
        let vote = OperationDecision(id: try review.identifier("operationID"), fingerprint: try review.field("digest"),
                                     sequence: try #require(detail.sequence), approve: mode != "reject")
        let privateRow = try #require(waiting.components.receipts[vote.id])
        #expect(privateRow["summary"] == nil && privateRow["review"] == nil)
        #expect(privateRow["payload"]?["edit"]?["enabled"] == .bool(false))
        #expect(privateRow["payload"]?["edit"]?["ruleVersion"] == .int(1))
        #expect(privateRow["payload"]?["edit"]?["workspaceID"] == .id(f.workspace))
        #expect(privateRow["payload"]?["edit"]?["rule"] == .id(ruleID))
        await #expect(throws: (any Error).self) { try await service.decide(task, input: vote, device: UUID()) }
        switch mode {
        case "stale", "version", "workspace", "cancel":
            try await store.update { state in
                if mode == "cancel" { _ = try state.cancelReply(task); return }
                if mode == "stale" { state.contextRevision = (state.contextRevision ?? 0) + 1 }
                else {
                    var fields = try #require(original.objectValue)
                    if mode == "version" { fields["version"] = .int(2) }
                    else { fields["workspace"] = .id(UUID()) }
                    state.components.rules[ruleID] = .object(fields)
                }
                state.revise()
            }
            await #expect(throws: (any Error).self) { try await service.decide(task, input: vote, device: reviewer) }
        default:
            _ = try await service.decide(task, input: vote, device: reviewer)
            await #expect(throws: (any Error).self) { try await service.decide(task, input: vote, device: requester) }
            if mode != "reject" {
                let resumed = try #require(try await store.claimQueuedReply())
                #expect(resumed.run.id == task && resumed.owner != target.owner)
                if !["approve", "reverse"].contains(mode) {
                    try await store.update { state in
                        switch mode {
                        case "revoke": state.app.devices.removeAll { $0.id == reviewer }
                        case "binding":
                            let index = try #require(state.bindings?.firstIndex { $0.id == f.binding.id })
                            state.bindings?[index].generation = UUID()
                        case "expire", "tamper":
                            var row = try #require(state.components.receipts[vote.id]?.objectValue)
                            if mode == "expire" { row["timestamp"] = .int(1) }
                            else {
                                var payload = try #require(row["payload"]?.objectValue)
                                var edit = try #require(payload["edit"]?.objectValue)
                                edit["enabled"] = .bool(true)
                                payload["edit"] = .object(edit)
                                row["payload"] = .object(payload)
                                row["digest"] = .string(try TaskBasis.fingerprint(CJ.object(payload)))
                            }
                            state.components.receipts[vote.id] = .object(row)
                        default: break
                        }
                        state.revise()
                    }
                }
                let status = try await AreaHandoffExecution.run(resumed, gateway: gateway, registry: registry)
                #expect(status == (["approve", "reverse"].contains(mode) ? .completed : .failed))
            }
        }
        let final = await store.snapshot()
        let result = try final.automation(#require(final.components.rules[ruleID]))
        #expect(result.events.isEmpty && result.pending.isEmpty && result.spent == 0 && result.current == nil)
        #expect(final.context.calls.isEmpty && final.agentReceipts(source.run.id).isEmpty)
        #expect(final.handoffs?.records.count == 1 && final.agentReceipts(task).count == 1)
        #expect(try await store.claimQueuedReply() == nil)
        if ["approve", "reverse"].contains(mode) {
            #expect(result.status == .paused && !result.enabled && result.version == 2 && result.editedBy == reviewer)
            let expectedRevision = try #require(waiting.contextRevision) + 1
            #expect(final.contextRevision == expectedRevision)
            #expect(final.handoffs?.records[record.id]?.status == .completed)
            #expect(final.handoffs?.records[record.id]?.receipt == vote.id)
            #expect(final.components.receipts[vote.id]?["status"] == .string("ok"))
            #expect(final.components.receipts[vote.id]?["approver"] == .id(reviewer))
            #expect(final.components.receipts[vote.id]?["payload"] == nil)
            let restored = try #require(try StateStore<ServerState>.readExisting(directory: service.host.directory))
            #expect(restored.components.rules[ruleID] == final.components.rules[ruleID])
            #expect(restored.handoffs?.records[record.id]?.status == .completed)
            #expect(restored.runs.first { $0.id == task }?.status == .completed)
        } else {
            #expect(result.enabled && result.status == .ready)
            #expect(final.handoffs?.records[record.id]?.status != .completed)
            #expect(final.components.receipts[vote.id]?["status"] != .string("ok"))
        }
    }
}
