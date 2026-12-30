import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AreaHandoffProjectionTests {
    private typealias Fixture = AutomationAuthorizationTests.Fixture

    private func deliver(_ f: Fixture, chooseLater: Bool = false) async throws -> AreaHandoffRecord {
        let service = f.service
        let chat = Chat(title: "Home", role: .task)
        let model = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "test")
        try await service.store.update { state in
            try state.editAutomation(.object(f.request), device: f.creator.id)
            state.app.chats.append(chat)
            state.app.models = [model]
            state.app.settings.defaultModelID = chooseLater ? nil : model.id
            state.revise()
        }
        let input = NewMessage(text: "Pause rule Test", modelID: model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil,
                               selection: .legacyLookup(model, in: await service.store.snapshot()))
        _ = try await service.message(in: chat.id, input: input, deviceID: f.manager.id)
        let claim = try #require(try await service.store.claimQueuedReply())
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
        let proposal = try await gateway.ruleHandoff(claim: claim, in: service.store.snapshot())
        let id = try await gateway.deliverHandoff(proposal, claim: claim, store: service.store)
        let state = await service.store.snapshot()
        return try #require(state.handoffs?.records[id])
    }

    private func notice(_ id: UUID, in state: AppState) -> HandoffNotice? {
        state.chats.lazy.flatMap(\.messages).first { $0.id == id }?.handoff
    }

    private func verify(_ status: HandoffNotice.Status, _ record: AreaHandoffRecord, in app: AppState,
                        linked: Bool = true) throws {
        let receipt = try #require(notice(record.sourceTaskID, in: app))
        let incoming = try #require(notice(record.targetMessageID, in: app))
        #expect(!receipt.incoming && receipt.status == status && receipt.action == nil && receipt.pending == nil)
        #expect(incoming.incoming && incoming.status == status)
        #expect(incoming.action == (linked ? .pauseRule : nil))
        if linked {
            #expect(receipt.destination == .init(chat: record.targetChatID, message: record.targetMessageID))
            #expect(incoming.destination == .init(chat: record.sourceChatID, message: record.sourceMessageID))
        } else {
            #expect(incoming.destination == nil && incoming.pending == nil && receipt.destination == nil)
        }
        let wire = String(decoding: try JSONEncoder().encode([receipt, incoming]), as: UTF8.self)
        for denied in [record.proposal.source.id.uuidString, record.deviceID.uuidString,
                       record.proposal.source.signature, "Pause rule Test", "payload", "credential", "arguments"] {
            #expect(!wire.contains(denied))
        }
    }

    @Test func recipientProjectionAndSubscriptionRedactStaleLinks() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let service = f.service
        let cursor = try await service.bootstrap(deviceID: f.creator.id).cursor
        let record = try await deliver(f)
        let updates = try await service.changes(after: cursor, deviceID: f.creator.id, timeout: .zero)
        let commit = try #require(updates.commits.last)
        #expect(commit.invalidate)
        let projected = commit.patches.compactMap(\.message).compactMap(\.handoff)
        #expect(projected.count == 2)
        #expect(projected.allSatisfy { $0.status == .delivered && $0.destination != nil })
        let original = await service.store.snapshot()
        #expect(original.app.chats.flatMap(\.messages).allSatisfy { $0.handoff == nil })
        #expect(original.chatState.chats.flatMap(\.messages).allSatisfy { $0.handoff == nil })
        #expect(original.chatState(for: UUID()).chats.flatMap(\.messages).allSatisfy { $0.handoff == nil })
        for device in [f.creator.id, f.host.id, f.manager.id] {
            let boot = try await service.bootstrap(deviceID: device)
            let app = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(boot.state))
            try verify(.delivered, record, in: app)
        }
        var archived = original
        let target = try #require(archived.app.chats.firstIndex { $0.id == record.targetChatID })
        archived.app.chats[target].archivedAt = .now
        try verify(.delivered, record, in: archived.chatState(for: f.host.id), linked: false)
        var changed = original
        changed.bindings?[0].generation = UUID()
        try verify(.delivered, record, in: changed.chatState(for: f.creator.id), linked: false)
        try await service.store.update { state in
            state.app.devices.removeAll { $0.id == f.manager.id }
            state.revokeReplies(from: f.manager.id)
            state.revise()
        }
        let redacted = try await service.changes(after: cursor, deviceID: f.host.id, timeout: .zero)
        let historical = redacted.commits.flatMap(\.patches).compactMap(\.message).compactMap(\.handoff)
        #expect(historical.count == 2 && historical.allSatisfy { $0.destination == nil && $0.action == nil })
        try verify(.cancelled, record, in: try await service.bootstrap(deviceID: f.host.id).state, linked: false)
        await #expect(throws: (any Error).self) { _ = try await service.bootstrap(deviceID: f.manager.id) }
    }

    @Test func modelSelectionRequiresFreshRouteAndCannotRunTwice() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let service = f.service
        let record = try await deliver(f, chooseLater: true)
        let waiting = try await service.state(deviceID: f.host.id)
        try verify(.needsModel, record, in: waiting)
        #expect(notice(record.targetMessageID, in: waiting)?.pending == record.id)
        let model = try #require(waiting.models.first)
        let route = try #require(ChatModelRoute(model, in: waiting))
        let valid = HandoffStart(route: route, approveCloud: false)
        await #expect(throws: (any Error).self) {
            _ = try await service.startHandoff(record.id, input: valid, deviceID: f.host.id)
        }
        _ = try await service.selectChatModel(model.id, in: record.targetChatID, deviceID: f.creator.id)
        await #expect(throws: (any Error).self) {
            _ = try await service.startHandoff(record.id, input: .init(route: route, approveCloud: true), deviceID: f.host.id)
        }
        await #expect(throws: (any Error).self) {
            _ = try await service.startHandoff(record.id, input: valid, deviceID: UUID())
        }
        async let a = service.startHandoff(record.id, input: valid, deviceID: f.host.id)
        async let b = service.startHandoff(record.id, input: valid, deviceID: f.manager.id)
        for state in try await [a,b] {
            try verify(.delivered, record, in: state)
            #expect(notice(record.targetMessageID, in: state)?.pending == nil)
            #expect(state.tasks.filter { $0.chatID == record.targetChatID }.count == 1)
        }
    }

    @Test(arguments: ["approve", "reject", "cancel", "failure"])
    func bothChatsFollowOnlyTheOwnerReceipt(_ mode: String) async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let service = f.service, store = service.store
        let record = try await deliver(f)
        let cursor = try await service.bootstrap(deviceID: f.manager.id).cursor
        let target = try #require(try await store.claimQueuedReply())
        let registry = ComponentRegistry(workspace: service.host.directory)
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: .init())
        try verify(.processing, record, in: try await service.state(deviceID: f.host.id))
        let result = try await AreaHandoffExecution.run(target, gateway: gateway, registry: registry)
        try #require(result == .waiting)
        try verify(.awaitingApproval, record, in: try await service.state(deviceID: f.creator.id))
        let details = try await service.operationDetails(record.targetTaskID, device: f.creator.id)
        let row = try #require(details.componentReview)
        let vote = OperationDecision(id: try row.identifier("operationID"), fingerprint: try row.field("digest"),
                                     sequence: try #require(details.sequence), approve: mode != "reject")
        if mode == "cancel" {
            _ = try await service.cancelTask(record.targetTaskID, deviceID: f.host.id)
        } else {
            _ = try await service.decide(record.targetTaskID, input: vote, device: f.creator.id)
            if mode != "reject" {
                let resumed = try #require(try await store.claimQueuedReply())
                if mode == "failure" {
                    try await store.update { state in
                        var fields = try #require(state.components.receipts[vote.id]?.objectValue)
                        fields["timestamp"] = .int(1)
                        state.components.receipts[vote.id] = .object(fields)
                        state.revise()
                    }
                }
                _ = try await AreaHandoffExecution.run(resumed, gateway: gateway, registry: registry)
            }
        }
        let expected: HandoffNotice.Status = switch mode {
        case "approve": .completed
        case "reject": .declined
        case "cancel": .cancelled
        default: .failed
        }
        let delta = try await service.changes(after: cursor, deviceID: f.manager.id, timeout: .zero)
        #expect(delta.commits.last?.invalidate == true)
        let durable = try #require(try StateStore<ServerState>.readExisting(directory: service.host.directory))
        try verify(expected, record, in: durable.chatState(for: f.manager.id))
        try verify(expected, record, in: try await service.state(deviceID: f.host.id))
        if mode == "approve" {
            let decoder = JSONDecoder()
            decoder.userInfo[.legacyChatProjection] = true
            let old = try decoder.decode(AppState.self, from: JSONEncoder().encode(durable.chatState(for: f.manager.id)))
            let source = try #require(old.chats.flatMap(\.messages).first { $0.id == record.sourceTaskID })
            #expect(source.handoff == nil && source.text.contains("Change completed"))
            var noReceipt = durable
            noReceipt.components.receipts[vote.id] = nil
            let withdrawn = noReceipt.chatState(for: f.creator.id)
            #expect(notice(record.sourceTaskID, in: withdrawn)?.status == .unknown)
        }
    }

    @Test(arguments: [false, true])
    func interruptedTargetNeverReplaysAnUncertainWrite(_ dispatched: Bool) async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let service = f.service, store = service.store
        let record = try await deliver(f)
        let task = record.targetTaskID
        _ = try #require(try await store.claimQueuedReply())
        try await store.update { state in
            if dispatched {
                let id = UUID()
                state.components.receipts[id] = .object(["source": .string("agent"), "task": .id(task),
                    "operation": .string("pauseRule"), "status": .string("dispatching")])
                try state.updateHandoff(for: task, status: .processing, receipt: id)
            }
            state.recoverChatQueue()
            state.context.replyRevision = state.app.revision + 1
            state.revise()
        }
        let boot = try await service.bootstrap(deviceID: f.host.id)
        try verify(dispatched ? .unknown : .interrupted, record, in: boot.state)
        let event = try #require(boot.progress.first { $0.taskID == task })
        await #expect(throws: (any Error).self) { _ = try await service.resumeTask(task, deviceID: f.host.id) }
        if dispatched {
            #expect(event.reason == .deliveryUnknown)
            await #expect(throws: (any Error).self) {
                _ = try await service.resumeTask(task, after: event.sequence, deviceID: f.host.id)
            }
            let cancelled = try await service.cancelTask(task, deviceID: f.creator.id)
            try verify(.unknown, record, in: cancelled)
            #expect(try await store.claimQueuedReply() == nil)
        } else {
            _ = try await service.resumeTask(task, after: event.sequence, deviceID: f.host.id)
            let resumed = try #require(try await store.claimQueuedReply())
            #expect(resumed.run.id == task && resumed.run.handoffID == record.id)
        }
        let final = await store.snapshot()
        #expect(final.components.rules[record.proposal.source.id]?["enabled"] == .bool(true))
    }
}
