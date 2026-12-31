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

    @Test func restartKeepsLookupChargesAndRejectsEveryOldResult() async throws {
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
        #expect(await restarted.store.snapshot().runs.first?.status == .waiting)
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
        #expect(latest.context.requests[id]?.lookupCount == 3)
        // The third reservation still counts before a transport timestamp exists.
        #expect(latest.consumedLookups(for: id) == 3)
        var legacy = latest
        legacy.context.requests[id]?.basis?.selectionPolicy = 3
        legacy.context.requests[id]?.basis?.ordinaryToolsVersion = 1
        #expect(throws: StorageError.self) { try active.validate(in: legacy, model: model) }
        #expect(throws: StorageError.self) { try legacy.reserveCall(UUID(), for: active, purpose: .lookup, modelID: model.id) }
        #expect(legacy.consumedLookups(for: id) == 3)
        try latest.reserveCall(UUID(), for: active, purpose: .lookup, modelID: model.id)
        #expect(latest.consumedLookups(for: id) == 4)
        var corrupt = latest
        corrupt.context.requests[id]?.lookupCount = nil
        // Losing the counter must not release the two prior dispatched calls.
        #expect(corrupt.consumedLookups(for: id) == 2)
        var loaded = ServerState()
        let rows = try corrupt.workspaceRows()
        #expect(throws: StorageError.self) { try loaded.restoreRows(rows) }
        #expect(latest.runs[0].status == .running && latest.app.chats[0].messages.count == 1)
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
        #expect(copy?.app.chats[0].messages.count == 1 && copy?.runs[0].status == .running)
        #expect(copy?.app.metrics.requests == 0 && copy?.context.traces[id] == nil)
        #expect(copy?.context.calls[confirmed.id]?.receivedAt == nil)
        let removed = sqlite3_exec(db, "DROP TRIGGER fail_trace", nil, nil, nil)
        try #require(removed == SQLITE_OK)
        try await store.update(commit)
        await #expect(throws: ObsoleteAttempt.self) { try await store.update(commit) }
        let after = await store.snapshot()
        #expect(after.app.chats[0].messages.map(\.text) == ["Question", "Done"])
        #expect(after.runs[0].status == .completed && after.app.metrics.requests == 1)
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
        let input = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        let pin = try #require(state.context.requests[id])
        var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: model, registry: registry, base: input)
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

extension ReplyLifecycleTests {
    @Test func journalFailureRollsBackCheckpointCursorAndBusinessMutation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, _, id) = try await fixture(root)
        let store = service.store
        let device = try #require(await store.snapshot().app.devices.first?.id)
        let active = try #require(try await store.claimQueuedReply())
        let before = try await service.bootstrap(deviceID: device)
        let step = UUID()
        try await store.auxiliary { _, tx in
            try tx.write("""
                CREATE TRIGGER reject_journal BEFORE INSERT ON sync_v1_log
                BEGIN SELECT RAISE(ABORT, 'test rollback'); END
                """)
        }
        await #expect(throws: StorageError.self) {
            try await store.recordProgress(active, stepID: step, expectedStep: 0, phase: .verified,
                                           checkpoint: .init(claim: active, step: 1))
        }
        await #expect(throws: StorageError.self) { try await service.cancelTask(id) }
        let after = try await service.bootstrap(deviceID: device)
        #expect(after.cursor == before.cursor && after.progress == before.progress)
        #expect(after.state.tasks.first?.status == .running && before.state.revision == after.state.revision)
        let disk = try StateStore<ServerState>.readExisting(directory: root)
        #expect(disk?.runs.first?.status == .running)
        let checkpoint = try await store.inspect { _, tx in try TaskLedger(tx).checkpoint(active) }
        #expect(checkpoint == nil)
        try await store.auxiliary { _, tx in try tx.write("DROP TRIGGER reject_journal") }
        let event = try await store.recordProgress(active, stepID: step, expectedStep: 0, phase: .verified,
                                                    checkpoint: .init(claim: active, step: 1))
        let duplicate = try await store.recordProgress(active, stepID: step, expectedStep: 0, phase: .verified)
        #expect(event.sequence == duplicate.sequence && event.sequence == 3)
        await #expect(throws: ObsoleteAttempt.self) {
            try await store.recordProgress(active, stepID: UUID(), expectedStep: 0, phase: .verified)
        }
        let page = try await service.changes(after: before.cursor, deviceID: device, timeout: .zero)
        #expect(page.commits.count == 1 && page.cursor.position == before.cursor.position + 1)
        // Abandon the original actor without reading its notifications.
        let recovered = try await AidesService(host: service.host)
        let replay = try await recovered.changes(after: before.cursor, deviceID: device, timeout: .zero)
        #expect(replay.commits.flatMap(\.events).map(\.phase) == [.verified, .waiting])
        #expect(replay.cursor.generation == before.cursor.generation)
        let saved = try await recovered.store.inspect { _, tx in try TaskLedger(tx).checkpoint(active) }
        #expect(saved?.step == 1)
        _ = try await recovered.cancelTask(id)
        let removed = try await recovered.store.inspect { _, tx in try TaskLedger(tx).checkpoint(active) }
        #expect(removed == nil)
        await #expect(throws: ObsoleteAttempt.self) {
            try await recovered.store.recordProgress(active, stepID: UUID(), expectedStep: 1, phase: .gap)
        }
    }

    @Test func pagingRetentionRebuildAndUpgradePreserveTheWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, _, taskID) = try await fixture(root)
        let store = service.store
        let owner = try #require(await store.snapshot().app.devices.first?.id)
        let active = try #require(try await store.claimQueuedReply())
        let base = try await service.bootstrap(deviceID: owner)
        for step in 0..<102 {
            _ = try await store.recordProgress(active, stepID: UUID(), expectedStep: step, phase: .verified,
                                                checkpoint: .init(claim: active, step: step + 1))
        }
        let first = try await service.changes(after: base.cursor, deviceID: owner, timeout: .zero)
        #expect(first.commits.count == 100 && first.hasMore)
        let last = try await service.changes(after: first.cursor, deviceID: owner, timeout: .zero)
        #expect(last.commits.count == 2 && !last.hasMore)
        try await store.auxiliary { _, tx in
            let ledger = TaskLedger(tx)
            var head = try ledger.head()
            try ledger.compact(&head, keeping: 2)
        }
        let expired = try await service.changes(after: base.cursor, deviceID: owner, timeout: .zero)
        let gap = try await service.taskProgress(taskID, after: 0, deviceID: owner)
        #expect(expired.reset && gap.reset && gap.summary?.sequence == 104)
        let saved = try await store.inspect { _, tx in try TaskLedger(tx).checkpoint(active) }
        #expect(saved?.step == 102)
        _ = try await service.cancelTask(taskID)
        try await store.auxiliary { _, tx in
            for table in ["head", "events", "summary", "checkpoint", "log"] {
                try tx.write("DROP TABLE sync_v1_\(table)")
            }
        }
        let disk = try StateStore<ServerState>.readExisting(directory: root)
        #expect(disk?.app.chats.first?.messages.first?.id == active.origin)
        let count = try await store.inspect { _, tx in try tx.number("SELECT count(*) FROM sqlite_master WHERE name LIKE 'sync_v1_%'") }
        #expect(count == 0)
        let once = try await AidesService(host: service.host)
        let twice = try await AidesService(host: service.host)
        let upgraded = try await twice.bootstrap(deviceID: owner)
        let original = try await once.bootstrap(deviceID: owner)
        #expect(original.cursor == upgraded.cursor && upgraded.cursor.generation != base.cursor.generation)
        #expect(upgraded.state.tasks.first?.status == .cancelled && upgraded.state.tasks.first?.id == taskID)
        #expect(upgraded.state.chats.first?.messages.first?.text == "Question")
        let reset = try await twice.changes(after: last.cursor, deviceID: owner, timeout: .zero)
        #expect(reset.reset)
    }
}

extension ReplyLifecycleTests {
    @Test func twoPairedRetriesCannotAcknowledgeTheNextInterruption() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, _, id) = try await fixture(root)
        let owner = try #require(await service.store.snapshot().app.devices.first?.id)
        let peer = try await service.pair(code: service.host.createInvite(), name: "Peer").deviceID
        let claim = try #require(try await service.store.claimQueuedReply())
        _ = try await service.store.recordProgress(claim, stepID: UUID(), expectedStep: 0, phase: .verified,
                                                    checkpoint: .init(claim: claim, step: 1))
        let server = try await AidesService(host: service.host)
        let waiting = try await server.taskProgress(id, after: 0, deviceID: owner)
        let version = try #require(waiting.summary?.sequence)
        let successes = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for device in [owner, peer] {
                group.addTask { (try? await server.resumeTask(id, after: version, deviceID: device)) != nil }
            }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        #expect(successes == 1)
        let next = try #require(try await server.store.claimQueuedReply())
        #expect(next.owner != claim.owner)
        await #expect(throws: ObsoleteAttempt.self) {
            try await server.store.recordProgress(claim, stepID: UUID(), expectedStep: 1, phase: .ready)
        }
        try await server.store.update { state in try state.stopReply(next, status: .waiting, reason: "Interrupt") }
        await #expect(throws: (any Error).self) { try await server.resumeTask(id, after: version, deviceID: peer) }
        await #expect(throws: (any Error).self) { try await server.resumeTask(id) }
        let again = try await server.taskProgress(id, after: version, deviceID: owner)
        #expect(again.events.map(\.phase) == [.resumed, .started, .waiting])
        try await server.store.auxiliary { _, tx in
            try tx.write("UPDATE sync_v1_checkpoint SET payload=? WHERE task=?", [.blob(Data("{}".utf8)), .id(id)])
        }
        await #expect(throws: (any Error).self) {
            try await server.resumeTask(id, after: again.summary?.sequence, deviceID: peer)
        }
        #expect(await server.store.snapshot().runs.first?.status == .waiting)
    }
}
