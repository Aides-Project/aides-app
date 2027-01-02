import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import struct Vapor.Abort

struct SubagentDispatchTests {
    private struct Fixture: Sendable {
        let gateway: ModelGateway
        let claim: ClaimedReply
        let pin: ContextRequest
        let model: ModelProfile
        let message: ModelMessage
        let registry: ComponentRegistry

        init(root: URL, cloud: Bool = false, granted: Bool = true, review: Bool? = nil) async throws {
            let host = try AidesServer.Host(environment: [
                "AIDES_DATA_DIR": root.appending(path: "workspace").path,
                "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path
            ])
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, receive in
                    var count = 0
                    for line in try HomeResearchReceiverTests.ProviderReply.delta.events(answer: "late text") {
                        try await receive(line)
                        count += line.count
                    }
                    return count
                }, localGenerate: { request, _, _ in
                    let allowed = try #require(review as Bool?)
                    #expect(request.provider == .mlx && request.apiKey == nil)
                    #expect(request.context.currentMessage.text.contains("TQ53"))
                    return ModelOutput(text: allowed ? #"{"allowed":true}"# : #"{"allowed":false}"#,
                                       inputTokens: 13, outputTokens: 4)
                })
            let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: client) { "" }
            let device = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
            let chat = Chat(title: "Checks", role: .task)
            let local = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "fixture")
            try await service.store.update { state in
                state.app.chats = [chat]
                state.app.models.append(local)
            }
            var selection: TurnSelection?
            var route: ChatModelRoute?
            if cloud {
                let plan = try await SubscriptionBudgetTests.authorize(service, device: device)
                let connection = try #require(plan.connectionID)
                let enabled = try await service.enableCloudConnection(connection, deviceID: device)
                let target = try #require(ChatModelRoute(plan, in: enabled))
                let snapshot = await service.store.snapshot()
                var consent = TurnSelection(revision: try #require(snapshot.contextRevision))
                consent.modelID = target.modelID
                consent.preferenceRevision = snapshot.app.settings.preferenceRevision
                consent.connectionID = target.connectionID
                consent.credentialRevision = target.credentialRevision
                consent.lookup = true
                if granted { consent.subagents = true }
                selection = consent
                route = target
            }
            let library: LocalModelLibrary
            if review != nil {
                library = try await ReviewTestLibrary(root: root, store: service.store).library
                let reviewer = try #require(await service.store.snapshot().app.models.first { $0.supportsLocalReview })
                try await service.store.update { $0.app.settings.reviewModelID = reviewer.id }
            } else { library = service.localModels }
            let text = "Compare the launch dates for the north and south teams."
            if !cloud && granted {
                let snapshot = await service.store.snapshot()
                route = try #require(ChatModelRoute(local, in: snapshot.app))
                var consent = TurnSelection(revision: snapshot.contextRevision ?? 0)
                consent.modelID = local.id
                consent.preferenceRevision = snapshot.app.settings.preferenceRevision
                consent.lookup = true
                consent.subagents = true
                selection = consent
            }
            if granted { selection?.sharedSubagentInput = SharedSubagentInput(text) }
            let submission = NewMessage(text: text,
                modelID: route?.modelID ?? local.id, approveCloud: cloud, cloudPreferenceRevision: nil,
                computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                selection: selection, expectedRoute: route, requestID: UUID())
            _ = try await service.message(in: chat.id, input: submission, deviceID: device)
            let active = try #require(try await service.store.claimQueuedReply())
            let state = await service.store.snapshot()
            let recipient = try #require(state.replyProfile(for: active.run))
            let request = try #require(state.context.requests[active.run.id])
            try #require(request.permitsSubagents == granted)
            let initial = try ChatContextPreparation.prepare(work: active.run, model: recipient, snapshot: state)
            // Simulate a received, ordinary planning turn. The child handoffs
            // below all go through the real gateway and SQLite journal.
            try await service.store.update { state in
                let first = CallResult(id: UUID(), output: .init(text: "plan", inputTokens: 8, outputTokens: 2))
                try state.reserveCall(first.id, for: active, purpose: .lookup, modelID: recipient.id)
                state.context.calls[first.id]?.dispatchedAt = .now
                state.receive(first, for: active.owner)
                state.revise()
            }
            gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
            claim = active
            pin = request
            model = recipient
            message = initial.currentMessage
            registry = ComponentRegistry(workspace: host.directory)
        }

        func policy(_ id: UUID?, round: Int = 1, extra: [ContextBlock] = []) -> DispatchPolicy {
            let blocks = extra
            let local = model.kind.isLocal
            let input = ModelContext(applicationInstructions: "Read-only analysis TQ53.", currentMessage: message)
                .including(blocks, localOnly: local, removalOrder: [])
            let dependencies = PlanDependencies(local: local, scopeRevision: pin.scope.revision,
                                                taskID: pin.taskID, attemptID: pin.attemptID)
            let plan = ContextPlan(purpose: .lookup, input: input, trace: .init(), dependencies: dependencies)
            var policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            policy.lookupDeadline = .now + .seconds(30)
            policy.subagent = .init(id: id, round: round, digest: String(repeating: "a", count: 64))
            return policy
        }

        func spawn(_ id: UUID) async throws {
            try await gateway.store.updateSubagent(claim, event: .spawn([
                .init(id: id, ordinal: 1, local: model.kind.isLocal, source: .message)
            ]))
        }

        @discardableResult
        func call(_ id: UUID?, round: Int = 1) async throws -> CallResult {
            let result = try await gateway.invoke(policy(id, round: round))
            try await gateway.account(result, owner: claim.owner)
            return result
        }
    }

    @Test func noSendWithoutSeparateGrantLiveRoundAndBoundMaterial() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let denied = try await Fixture(root: root.appending(path: "denied"), cloud: true, granted: false)
        let id = UUID()
        await #expect(throws: ApprovalExpired.self) { try await denied.call(id) }
        #expect(await denied.gateway.store.snapshot().subagentCalls(denied.pin.taskID) == 0)
        let f = try await Fixture(root: root.appending(path: "local"))
        await #expect(throws: ObsoleteAttempt.self) { try await f.call(nil) }
        try await f.spawn(id)
        await #expect(throws: ObsoleteAttempt.self) { try await f.call(id) }
        let store = f.gateway.store
        try await store.updateSubagent(f.claim, event: .start(id))
        await #expect(throws: ApprovalExpired.self) { try await f.call(id, round: 3) }
        await #expect(throws: ApprovalExpired.self) { try await f.call(nil, round: 4) }
        var tools = ContextBlock(.progress, citation: "Menu", label: "Menu", text: "No tools")
        tools.offers = [.init("A", "Write", op: "write")]
        for block in [tools, ContextBlock(.reference, citation: "R1", label: "Unbound", text: "secret")] {
            await #expect(throws: ApprovalExpired.self) { try await f.gateway.invoke(f.policy(id, extra: [block])) }
        }
        let large = ContextBlock(.progress, citation: "X", label: "Oversize", text: String(repeating: "x", count: 33_000))
        await #expect(throws: ModelExecutionError.inputLimit) { try await f.gateway.invoke(f.policy(id, extra: [large])) }
        try await store.updateSubagent(f.claim, event: .finish(id, .cancelled))
        await #expect(throws: ObsoleteAttempt.self) { try await f.call(id) }
        #expect(await store.snapshot().subagentCalls(f.pin.taskID) == 0)
    }

    @Test func subscriptionRefusalConsumesOneSlotAndCannotBeReplayed() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root: root, cloud: true)
        let child = UUID()
        try await f.spawn(child)
        try await f.gateway.store.updateSubagent(f.claim, event: .start(child))
        await #expect(throws: ModelExecutionError.rejected) { try await f.call(child) }
        await #expect(throws: StorageError.self) { try await f.call(child) }
        let state = await f.gateway.store.snapshot()
        #expect(state.subagentCalls(f.pin.taskID) == 1)
        #expect(state.consumedLookups(for: f.pin.taskID) == 1)
        // The provider refused the answer but reported usage in its final event.
        let calls = state.context.calls.values.filter { $0.subagent?.id == child }
        try #require(calls.count == 1)
        let receipt = calls[0]
        #expect(receipt.dispatchedAt != nil && receipt.receivedAt != nil)
        #expect(receipt.inputTokens == 41 && receipt.outputTokens == 12)
        #expect((receipt.networkBytes ?? 0) > 0)
        let messages = state.app.chats.flatMap(\.messages)
        #expect(!messages.contains { $0.text.contains("late text") || $0.text.contains("QK39") })
    }

    @Test(arguments: [true, false])
    func localReviewIsBoundToTheAssignmentBeforeSubscriptionDispatch(_ allow: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root: root, cloud: true, review: allow)
        let child = UUID()
        try await f.spawn(child)
        try await f.gateway.store.updateSubagent(f.claim, event: .start(child))
        if allow {
            // Only an authorized request reaches this deliberately refusing provider.
            await #expect(throws: ModelExecutionError.rejected) { try await f.call(child) }
        } else {
            await #expect(throws: ApprovalExpired.self) { try await f.call(child) }
        }
        let state = await f.gateway.store.snapshot()
        let reviews = state.context.calls.values.filter { $0.purpose == .review }
        #expect(reviews.count == 1 && reviews.first?.subagent == f.policy(child).subagent)
        #expect(reviews.first?.receivedAt != nil && reviews.first?.inputTokens == 13)
        #expect(state.subagentCalls(f.pin.taskID) == (allow ? 1 : 0))
        try state.validateSubagentCalls()
    }

    @Test func childrenAndCoordinatorShareDurableLimitWithoutChargingOrdinaryLookups() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root: root)
        let ids = [UUID(), UUID(), UUID()]
        let store = f.gateway.store
        let children = ids.enumerated().map {
            SubagentProgress(id: $0.element, ordinal: $0.offset + 1, local: true, source: .message)
        }
        try await store.updateSubagent(f.claim, event: .spawn(children))
        for id in ids {
            try await store.updateSubagent(f.claim, event: .start(id))
            let result = try await f.call(id)
            try await f.gateway.account(result, owner: f.claim.owner)
            await #expect(throws: StorageError.self) { try await f.call(id) }
            try await store.updateSubagent(f.claim, event: .finish(id, .completed))
        }
        let coordinator = try await f.call(nil)
        await #expect(throws: StorageError.self) { try await f.call(nil) }
        try await store.updateSubagent(f.claim, event: .followUp(ids[0]))
        try await store.updateSubagent(f.claim, event: .start(ids[0], round: 2))
        try await f.call(ids[0], round: 2)
        try await store.updateSubagent(f.claim, event: .finish(ids[0], .completed, round: 2))
        try await f.call(nil, round: 2)
        await #expect(throws: StorageError.self) { try await f.call(nil, round: 3) }
        let task = f.pin.taskID
        let restored = try await SubscriptionBudgetTests.subscriptionHost(f.gateway.host) { "" }
        let state = await restored.store.snapshot()
        #expect(state.runs.first?.status == .failed)
        #expect(state.runs.first?.summary().error == RunSummary.reselectForNewMessage)
        #expect(state.subagentCalls(task) == 6 && state.consumedLookups(for: task) == 1)
        #expect(state.app.metrics.requests == 7)
        let receipt = try #require(state.context.calls[coordinator.id])
        let data = try AppJSON.encoder().encode(receipt)
        let raw = String(decoding: data, as: UTF8.self)
        #expect(!raw.contains("TQ53") && !raw.contains("north"))
        var damaged = state
        let replaced = raw.replacingOccurrences(of: String(repeating: "a", count: 64),
                                                with: String(repeating: "b", count: 64))
        damaged.context.calls[coordinator.id] = try AppJSON.decoder().decode(ModelCallRecord.self, from: Data(replaced.utf8))
        #expect(throws: StorageError.self) { try damaged.validateSubagentCalls() }
        await #expect(throws: Abort.self) { _ = try await restored.resumeTask(task) }
        #expect(try await restored.store.claimQueuedReply() == nil)
        #expect(state.context.requests[task]?.attemptID == f.claim.owner.attemptID)
        #expect(await restored.store.snapshot().subagentCalls(task) == 6)
    }
}
