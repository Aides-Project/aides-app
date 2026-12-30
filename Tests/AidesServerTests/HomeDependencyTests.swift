import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeDependencyTests {
    /// Exercise the actual agent request, owner approval and operation commit.
    /// A delivered message or a human approval alone cannot stand in for a result.
    @Test(arguments: [false, true])
    func pauseReceiptIsRecheckedOnReadAndRestart(_ localOnly: Bool) async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        let service = f.service, store = service.store
        let registry = ComponentRegistry(workspace: service.host.directory)
        let model = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "fixture")
        let area = Area(name: "旅行", icon: .airplane, sortOrder: 1)
        let chat = Chat(title: "Travel plans", role: .task, areaID: area.id)
        let rule = try await store.update { state in
            let index = try #require(state.bindings?.firstIndex { $0.id == f.binding.id })
            state.bindings?[index].eligible = !localOnly
            var payload = f.request
            payload["name"] = .string("每日提醒")
            try state.editAutomation(.object(payload), device: f.host.id)
            state.app.areas.append(area)
            state.app.chats.append(chat)
            state.app.models = [model]
            state.app.settings.defaultModelID = model.id
            state.revise()
            return try #require(state.components.rules.keys.first)
        }
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: .init())
        let input = NewMessage(text: "暂停Test领域的自动化规则每日提醒", modelID: model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil,
                               selection: .legacyLookup(model, in: await store.snapshot()))
        _ = try await service.message(in: chat.id, input: input, deviceID: f.creator.id)
        let origin = try #require(try await store.claimQueuedReply())
        let operations = OperationGateway(registry: registry)
        let proposal = try await operations.ruleHandoff(claim: origin, in: store.snapshot(), rule: rule)
        _ = try await operations.deliverHandoff(proposal, claim: origin, store: store)
        let target = try #require(try await store.claimQueuedReply())
        try #require(await AreaHandoffExecution.run(target, gateway: gateway, registry: registry) == .waiting)
        let waiting = await store.snapshot()
        #expect(waiting.homeDependencyFacts(for: f.creator.id, now: .now).isEmpty)
        let handoff = try #require(waiting.handoffs?.records.values.first)
        let pending = try #require(waiting.runs.first { $0.id == target.run.id })
        let shared = waiting.homeSharedFacts(now: .now)
        try #require(handoff.proposal.source.localOnly == localOnly)
        #expect(!shared.contains { $0.taskID == pending.id })
        let owner = waiting.homeFacts(for: f.creator.id, now: .now, shared: shared)
        let approval = try #require(owner.first { $0.taskID == pending.id })
        #expect(approval.kind == .approval && approval.receiptID == handoff.receipt)
        let reviewed = waiting.homeTask(pending, for: f.manager.id, now: .now)
        #expect(reviewed == (localOnly ? nil : approval))
        let other = waiting.homeFacts(for: f.manager.id, now: .now, shared: shared)
        #expect(other == (localOnly ? [] : owner))
        let projected = try waiting.homeSnapshot(for: f.manager.id, now: .now)
        #expect(projected.items.map(\.taskID) == (localOnly ? [] : [pending.id]))
        for id in [handoff.sourceChatID, handoff.targetChatID] {
            var hidden = waiting
            hidden.disabledMemory = [.chat(id)]
            #expect(hidden.homeFacts(for: f.creator.id, now: .now).isEmpty)
        }
        var forgotten = waiting
        forgotten.context.forgotten[handoff.sourceMessageID] = true
        #expect(forgotten.homeFacts(for: f.creator.id, now: .now).isEmpty)

        // The ordinary operation view has its own explicit review path.
        let details = try await service.operationDetails(target.run.id, device: f.manager.id)
        let review = try #require(details.componentReview)
        let decision = OperationDecision(id: try review.identifier("operationID"), fingerprint: try review.field("digest"),
                                         sequence: try #require(details.sequence), approve: true)
        _ = try await service.decide(target.run.id, input: decision, device: f.manager.id)
        let resumed = try #require(try await store.claimQueuedReply())
        let approved = await store.snapshot()
        #expect(approved.homeDependencyFacts(for: f.creator.id, now: .now).isEmpty)
        try #require(await AreaHandoffExecution.run(resumed, gateway: gateway, registry: registry) == .completed)

        let completed = await store.snapshot()
        let record = try #require(completed.handoffs?.records.values.first)
        let now = record.updatedAt.addingTimeInterval(1)
        #expect(completed.context.homeDependencyIDs == [record.id])
        let candidates = completed.homeDependencyFacts(for: f.creator.id, now: now)
        let item = try #require(candidates.first)
        #expect(candidates.count == 1 && item.kind == .dependency)
        #expect(item.chatID == chat.id && item.taskID == origin.run.id && item.areaID == area.id)
        #expect(item.receiptID == nil && item.sourceNames == ["每日提醒"])
        #expect(item.evidence.count >= 2 && !item.evidence.joined().contains("每日提醒"))
        #expect(!item.evidence.joined().contains(origin.run.id.uuidString))
        #expect(completed.homeDependencyFacts(for: UUID(), now: now).isEmpty)
        let peer = completed.homeDependencyFacts(for: f.manager.id, now: now)
        #expect(peer == (record.proposal.source.localOnly ? [] : candidates))
        let projection = try completed.homeSnapshot(for: f.creator.id, now: now)
        #expect(!projection.items.contains { $0.kind == .dependency })
        #expect(completed.runs.count == 2 && completed.context.calls.isEmpty)

        // Freeze real host evidence and simulate a classifier returning after
        // changes. No model can recreate a removed grant or message.
        let local = ModelProfile(name: "Offline", kind: .mlx, endpoint: "", model: "synthetic", downloadAvailable: true)
        var live = completed
        live.app.models.append(local)
        live.homeAgent?.settings.modelID = local.id
        let candidate = try #require(live.homeCandidates(for: f.creator.id, now: now).first { $0.kind == .dependency })
        let work = HomeObservation(device: f.creator.id, item: candidate, model: local)
        let ready = HomeAssessment(reason: .ready, references: ["E1", "E2", "E3"], inputTokens: 224, outputTokens: 10, window: 1024)
        let before = live
        var stale = HomeAgentAction(workspaceID: try #require(live.workspaceID), action: .read)
        stale.itemID = candidate.id
        stale.version = candidate.version
        #expect(throws: (any Error).self) { try live.applyHomeAction(stale, device: f.creator.id, now: now) }
        var insufficient = before
        let partial = HomeAssessment(reason: .ready, references: ["E1", "E2"], inputTokens: 224, outputTokens: 8, window: 1024)
        try work.commit(partial, in: &insufficient, now: now)
        #expect(insufficient.app.revision == before.app.revision)
        #expect(throws: (any Error).self) { try insufficient.applyHomeAction(stale, device: f.creator.id, now: now) }
        try work.commit(ready, in: &live, now: now)
        let accepted = try live.homeSnapshot(for: f.creator.id, now: now)
        #expect(accepted.items.contains { $0.kind == .dependency && $0.suggested && !$0.eligible })
        #expect(live.runs.count == before.runs.count && live.components.receipts == before.components.receipts)
        #expect(!work.valid(in: live, now: now))
        try live.applyHomeAction(stale, device: f.creator.id, now: now)
        for chatID in [record.sourceChatID, record.targetChatID] {
            var bounced = before
            for enabled in [false, true] {
                let edit = MemoryEdit(bounced.contextRevision ?? 0, .automatic(.chat(chatID), enabled))
                try bounced.editMemory(edit, device: f.creator.id)
                bounced.reconcileHome(now: now, force: true)
            }
            #expect(bounced.homeCandidates(for: f.creator.id, now: now).contains { $0.version == candidate.version })
            #expect(throws: CancellationError.self) { try work.commit(ready, in: &bounced, now: now) }
            var paused = live
            paused.disabledMemory = [.chat(chatID)]
            paused.reconcileHome(now: now, force: true)
            #expect(paused.homeCandidates(for: f.creator.id, now: now).isEmpty)
            #expect(paused.homeAgent?.entries[candidate.version]?.read == true)
            var revoked = paused
            revoked.context.forgotten[record.targetMessageID] = true
            revoked.reconcileHome(now: now, force: true)
            #expect(revoked.homeAgent?.entries[candidate.version] == nil)
            paused.disabledMemory = nil
            paused.reconcileHome(now: now, force: true)
            let restored = try paused.homeSnapshot(for: f.creator.id, now: now)
            #expect(restored.items.contains { $0.kind == .dependency && $0.isRead })
        }
        live.homeAgent?.settings.suggestions = false
        #expect(throws: (any Error).self) { try live.applyHomeAction(stale, device: f.creator.id, now: now) }
        for race in 0..<5 {
            var changed = before
            switch race {
            case 0: changed.workspaceID = UUID()
            case 1: changed.context.forgotten[record.sourceMessageID] = true
            case 2: changed.components.receipts[decision.id] = nil
            case 3: changed.app.devices.removeAll { $0.id == f.manager.id }
            default: changed.homeAgent?.settings.suggestions = false
            }
            #expect(throws: CancellationError.self) { try work.commit(ready, in: &changed, now: now) }
            #expect(changed.homeAgent?.entries[candidate.version]?.assessedBy == nil)
        }
        var restored = try #require(try StateStore<ServerState>.readExisting(directory: service.host.directory))
        restored.maintainHomeDependencies(now: now)
        #expect(restored.context.homeDependencyIDs == [record.id])
        #expect(restored.homeDependencyFacts(for: f.creator.id, now: now) == candidates)
        let expiry = try #require(item.expiresAt)
        #expect(restored.homeDependencyFacts(for: f.creator.id, now: expiry).isEmpty)
        restored.maintainHomeDependencies(now: expiry)
        #expect(restored.context.homeDependencyIDs?.isEmpty == true)

        func removed(_ change: (inout ServerState) throws -> Void) rethrows -> Bool {
            var current = completed
            try change(&current)
            return current.homeDependencyFacts(for: f.creator.id, now: now).isEmpty
        }
        #expect(removed { $0.components.receipts[decision.id] = nil })
        #expect(removed { $0.handoffs?.records[record.id]?.status = .unknown })
        #expect(removed { $0.app.devices.removeAll { $0.id == f.manager.id } })
        #expect(removed { $0.bindings?[0].generation = UUID() })
        // The connector can remain enabled at the same generation while the
        // settings that authorized the original operation have changed.
        #expect(try removed { state in
            var settings = try #require(state.components.settings[f.binding.id]?.objectValue)
            settings["expires"] = .int(Int(now.timeIntervalSince1970) + 120)
            state.components.settings[f.binding.id] = .object(settings)
        })
        #expect(removed { $0.disabledMemory = [.chat(record.sourceChatID)] })
        #expect(removed { $0.disabledMemory = [.chat(record.targetChatID)] })
        #expect(removed { $0.context.forgotten[record.sourceMessageID] = true })
        #expect(removed { $0.context.forgotten[record.targetMessageID] = true })
        #expect(removed { $0.app.chats.removeAll { $0.id == record.targetChatID } })
        #expect(removed { $0.workspaceID = UUID() })
        #expect(try removed { state in
            var fields = try #require(state.components.receipts[decision.id]?.objectValue)
            fields["ruleVersion"] = .int(1)
            state.components.receipts[decision.id] = .object(fields)
        })
        #expect(try removed { state in
            try state.editAutomation(.object(["action": .string("pauseRule"), "rule": .id(rule),
                                               "enabled": .bool(true), "ruleVersion": .int(2)]), device: f.manager.id)
        })
        #expect(try removed { state in
            try state.editAutomation(.object(["action": .string("removeRule"), "rule": .id(rule)]), device: f.manager.id)
            var sameName = f.request
            sameName["name"] = .string("每日提醒")
            try state.editAutomation(.object(sameName), device: f.host.id)
        })

        // Continuing the source conversation on another device withdraws the
        // suggestion for everyone without executing anything on their behalf.
        // Pausing the rule advanced the component revision. A stale selection
        // must neither enqueue a turn nor dismiss the verified dependency.
        try #require(input.selection?.revision != completed.contextRevision)
        await #expect(throws: (any Error).self) {
            try await service.message(in: chat.id, input: input, deviceID: f.manager.id)
        }
        let unchanged = await store.snapshot()
        #expect(unchanged.runs.count == completed.runs.count)
        #expect(unchanged.homeDependencyFacts(for: f.creator.id, now: now) == candidates)
        var followUp = input
        followUp.selection = .legacyLookup(model, in: unchanged)
        _ = try await service.message(in: chat.id, input: followUp, deviceID: f.manager.id)
        let continued = await store.snapshot()
        #expect(continued.homeDependencyFacts(for: f.creator.id, now: now).isEmpty)
        #expect(continued.components.rules[rule] == completed.components.rules[rule])
    }

    @Test func countOnlyLinkedUnstartedFollowUpsOfWaitingTask() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let parent = try await ContinuityConversation(fixture: f).submit("Draft an outline")
        let first = try await f.sendFollowUp(to: parent, mode: .queue, "Expand section two")
        let next = try await f.sendFollowUp(to: parent, mode: .queue, "Prepare a summary", by: f.owner)
        let initial = await f.service.store.snapshot()
        #expect(initial.homeBlockedQueueCount(parent.run, for: f.owner) == 0)
        let reopened = try await AidesService(host: f.service.host)
        let waiting = await reopened.store.snapshot()
        let head = try #require(waiting.runs.first)
        #expect(head.status == .waiting && waiting.claimableReply == nil)
        #expect(waiting.homeBlockedQueueCount(head, for: f.owner) == 2)
        #expect(waiting.homeBlockedQueueCount(head, for: UUID()) == 0)
        var hidden = waiting
        hidden.disabledMemory = [.chat(head.chatID)]
        #expect(hidden.homeBlockedQueueCount(head, for: f.owner) == 0)
        let item = try #require(waiting.homeCandidates(for: f.owner, now: .now).first { $0.taskID == head.id })
        hidden.homeAgent?.entries[item.version]?.read = true
        hidden.reconcileHome(now: .now, force: true)
        #expect(hidden.homeAgent?.entries[item.version]?.read == true)
        hidden.context.forgotten[next.id] = true
        hidden.reconcileHome(now: .now, force: true)
        #expect(hidden.homeAgent?.entries[item.version] == nil)
        var unlinked = waiting
        let child = try #require(first.queuedTaskID)
        unlinked.context.requests[child]?.queuedAfter = UUID()
        #expect(unlinked.homeBlockedQueueCount(head, for: f.owner) == 1)
        unlinked.context.forgotten[next.id] = true
        #expect(unlinked.homeBlockedQueueCount(head, for: f.owner) == 0)
        let withdraw = ChatFollowUpWithdrawal(workspaceID: parent.owner.workspaceID, chatID: parent.chatID,
                                              taskID: head.id, id: first.id, queuedTaskID: child)
        _ = try await reopened.withdrawFollowUp(in: parent.chatID, input: withdraw, deviceID: f.peer)
        let remaining = await reopened.store.snapshot()
        #expect(remaining.homeBlockedQueueCount(head, for: f.owner) == 1)
        _ = try await reopened.cancelTask(head.id, deviceID: f.owner)
        let cancelled = await reopened.store.snapshot()
        #expect(cancelled.homeBlockedQueueCount(head, for: f.owner) == 0)
    }
}
