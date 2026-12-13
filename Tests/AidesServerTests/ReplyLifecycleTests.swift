import AidesCore
import AidesExecution
import Foundation
import SQLite3
import Testing
@testable import AidesServer

struct ReplyLifecycleTests {
    private func fixture(_ root: URL) async throws -> (AidesService, ModelProfile, UUID) {
        let service = try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": root.path]))
        let owner = try await service.pair(code: service.host.createInvite(), name: "Fixture").deviceID
        let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "fixture")
        let chat = Chat(title: "Chat", role: .task, awaitsAutomaticTitle: true)
        try await service.store.update { state in
            state.app.models = [model]
            state.app.chats = [chat]
        }
        let input = NewMessage(text: "Question", modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, selection: nil)
        let queued = try await service.message(in: chat.id, input: input, deviceID: owner)
        return (service, model, try #require(queued.tasks.first?.id))
    }

    @Test func twoLookupsThenRestartLeavesOneAndRejectsEveryOldResult() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, model, id) = try await fixture(root)
        #expect(await service.store.snapshot().context.requests[id]?.attemptID == nil)
        let first = try await service.store.claimQueuedReply()
        let old = try #require(first)
        #expect(try await service.store.claimQueuedReply() == nil)
        let late = CallResult(id: UUID(), output: .init(text: "Late", inputTokens: 11, outputTokens: 1))
        try await service.store.update { state in
            for request in [UUID(), late.id] {
                try state.reserveCall(request, for: old, purpose: .lookup, modelID: model.id)
                state.context.calls[request]?.dispatchedAt = .now
            }
        }
        let restarted = try await AidesService(host: service.host)
        #expect(await restarted.store.snapshot().app.tasks.first?.status == .waiting)
        #expect(try await restarted.store.claimQueuedReply() == nil)
        _ = try await restarted.resumeTask(id)
        let second = try await restarted.store.claimQueuedReply()
        let active = try #require(second)
        #expect(active.owner.attemptID != old.owner.attemptID)
        #expect(active.origin == old.origin)
        var latest = await restarted.store.snapshot()
        #expect(latest.context.requests[id]?.lookupCount == 2)
        #expect(latest.app.chats[0].messages.count == 1)
        #expect(throws: ObsoleteAttempt.self) { try latest.stopReply(old, status: .failed, reason: "late") }
        #expect(throws: ObsoleteAttempt.self) { try latest.completeReply(old, model: model, result: late, trace: .init()) }
        #expect(throws: ObsoleteAttempt.self) { try latest.reserveCall(UUID(), for: old, purpose: .lookup, modelID: model.id) }
        let accounted = latest.receive(late, for: old.owner)
        let duplicate = latest.receive(late, for: old.owner)
        #expect(accounted && !duplicate && latest.app.metrics.requests == 1)
        try latest.reserveCall(UUID(), for: active, purpose: .lookup, modelID: model.id)
        #expect(throws: StorageError.self) { try latest.reserveCall(UUID(), for: active, purpose: .lookup, modelID: model.id) }
        #expect(latest.context.requests[id]?.lookupCount == 3)
        var corrupt = latest
        corrupt.context.requests[id]?.lookupCount = nil
        var loaded = ServerState()
        let rows = try corrupt.workspaceRows()
        #expect(throws: StorageError.self) { try loaded.restoreRows(rows) }
        #expect(latest.app.tasks[0].status == .running && latest.app.chats[0].messages.count == 1)
    }

    @Test func failedPrivateRowWriteRollsBackFinalMessageUsageAndStatus() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, model, id) = try await fixture(root)
        let store = service.store
        let claimed = try await store.claimQueuedReply()
        let active = try #require(claimed)
        let confirmed = CallResult(id: UUID(), output: .init(text: "Done", inputTokens: 10, outputTokens: 2))
        try await store.update { state in
            try state.reserveCall(confirmed.id, for: active, purpose: .reply, modelID: model.id)
            state.context.calls[confirmed.id]?.dispatchedAt = .now
        }
        var db: OpaquePointer?
        guard sqlite3_open(root.appending(path: "aides.sqlite3").path, &db) == SQLITE_OK else { throw StorageError("fixture") }
        defer { sqlite3_close(db) }
        let fault = """
        CREATE TRIGGER fail_trace BEFORE INSERT ON context_v1
        WHEN NEW.key LIKE 'trace:%' BEGIN SELECT RAISE(ABORT, 'fixture'); END
        """
        let installed = sqlite3_exec(db, fault, nil, nil, nil)
        try #require(installed == SQLITE_OK)
        let commit: @Sendable (inout ServerState) throws -> Void = { state in
            try state.completeReply(active, model: model, result: confirmed, trace: .init())
        }
        await #expect(throws: StorageError.self) { try await store.update(commit) }
        let copy = try StateStore<ServerState>.readExisting(directory: root)
        #expect(copy?.app.chats[0].messages.count == 1 && copy?.app.tasks[0].status == .running)
        #expect(copy?.app.metrics.requests == 0 && copy?.context.traces[id] == nil)
        #expect(copy?.context.calls[confirmed.id]?.receivedAt == nil)
        let removed = sqlite3_exec(db, "DROP TRIGGER fail_trace", nil, nil, nil)
        try #require(removed == SQLITE_OK)
        try await store.update(commit)
        await #expect(throws: ObsoleteAttempt.self) { try await store.update(commit) }
        let after = await store.snapshot()
        #expect(after.app.chats[0].messages.map(\.text) == ["Question", "Done"])
        #expect(after.app.tasks[0].status == .completed && after.app.metrics.requests == 1)
        #expect(after.context.traces[id]?.inputTokens == 10)
    }
}

extension ReplyLifecycleTests {
    @Test func gatewayChargesAfterPreflightAndRejectsStaleTitle() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, model, id) = try await fixture(root)
        let first = try await service.store.claimQueuedReply()
        let claim = try #require(first)
        let state = await service.store.snapshot()
        let registry = ComponentRegistry(workspace: root)
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let input = try ChatContextPreparation.prepare(work: claim.work, model: model, snapshot: state)
        let pin = try #require(state.context.requests[id])
        var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.work, model: model, registry: registry, base: input)
        let rejected = ContextPlan(purpose: .lookup, input: input, trace: .init())
        await #expect(throws: ApprovalExpired.self) {
            try await gateway.invoke(.init(claim: claim, model: model, plan: rejected, registry: registry))
        }
        let rejectedState = await service.store.snapshot()
        #expect(rejectedState.context.calls.isEmpty && (rejectedState.context.requests[id]?.lookupCount ?? 0) == 0)
        let plan = try turn.plan(.reply, model: model)
        let answer = try await gateway.invoke(.init(claim: claim, model: model, plan: plan, registry: registry))
        try await service.store.update { state in
            try state.completeReply(claim, model: model, result: answer, trace: plan.trace)
        }
        let title = ContextPlan(purpose: .title, input: ChatTitleGeneration.context(for: state.app.chats[0].messages[0]),
                                trace: .init())
        let policy = DispatchPolicy(claim: claim, model: model, plan: title, registry: registry)
        let result = try await gateway.invoke(policy)
        var current = await service.store.snapshot()
        try policy.validate(current)
        #expect(current.context.calls[result.id]?.purpose == .title)
        #expect(current.context.calls[answer.id]?.receivedAt != nil)
        current.context.requests[id]?.attemptID = UUID()
        #expect(throws: ObsoleteAttempt.self) { try policy.validate(current) }
        #expect(current.app.chats[0].title == "Chat")
    }
}
