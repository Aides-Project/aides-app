import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

/// Exercise the live admission and SQLite stores. All model handoffs are
/// synthetic or locally intercepted. No provider, web or terminal is contacted.
struct LedgerContinuationTests {
    private func fixture(_ root: URL, pairedHost: Bool = false) async throws
        -> (AidesService, ClaimedReply, ModelProfile) {
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.path],
                                        deviceDescription: .init(family: .mini))
        let service = try await AidesService(host: host)
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        if pairedHost {
            let studio = try await service.pair(code: host.createInvite(), name: "Studio").deviceID
            let workspace = try #require(await service.store.snapshot().workspaceID)
            var registration = DeviceCall(.register, workspace: workspace)
            registration.profile = .init(studio, alias: "Studio", description: host.deviceDescription)
            registration.localProof = try host.createDesktopProof(workspace: workspace, device: studio)
            _ = try await service.deviceCall(registration, device: studio)
        }
        let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "fixture")
        let chat = Chat(title: "Ledger", role: .task)
        try await service.store.update { state in
            state.app.models = [model]
            state.app.chats = [chat]
            state.revise()
        }
        let input = NewMessage(text: "Synthetic ledger question", modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await service.message(in: chat.id, input: input, deviceID: peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let pin = try #require(await service.store.snapshot().context.requests[claim.run.id])
        try #require(pin.basis?.defaultTools == true && pin.permitsContinuedPlanning)
        if pairedHost {
            let offer = try #require(pin.ordinaryHostOffer)
            try #require(offer.host != peer && pin.deviceID == peer)
            let access = try #require(AgentToolAccess(ordinary: offer))
            #expect(access.stepLimit == nil && access.reviewEachAction)
        }
        return (service, claim, model)
    }

    func cloudFixture(_ root: URL, limit: Int? = nil, modelName: String = "gpt-test") async throws
        -> (AidesService, ClaimedReply, ModelProfile, ComponentRegistry, NewMessage) {
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id: modelName, name: "Fixture")] })
        let sender = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let key = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                 method: .openAIKey, deviceID: sender)
        let connection = try #require(key.cloudConnections?.first?.id)
        let enabled = try await service.enableCloudConnection(connection, deviceID: sender)
        let model = try #require(enabled.chatModels.first)
        let area = Area(name: "Synthetic", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Quota", role: .task, areaID: area.id)
        let registry = ComponentRegistry(workspace: root, onDocumentRead: { _ in Issue.record("Unexpected document read") })
        let doc = try await service.store.update { state -> LibraryDocument in
            state.app.areas = [area]
            state.app.chats = [chat]
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            var binding = ComponentBinding(area: area.id, component: try #require(state.installed?.keys.first),
                                           kind: .connector, entry: "documents")
            binding.eligible = true
            try state.bind(binding)
            let bytes = Data("Unrequested original".utf8)
            let item = LibraryDocument(binding: binding.id, name: "Unopened.md", digest: LocalImport.digest(bytes), version: 1)
            try LocalImport.makeDirectory(registry.file(item.id).deletingLastPathComponent())
            try bytes.write(to: registry.file(item.id))
            state.documents = [item]
            return item
        }
        let revision = try #require(await service.store.snapshot().contextRevision)
        var selection = TurnSelection(revision: revision)
        selection.modelID = model.id
        selection.connectionID = connection
        selection.credentialRevision = enabled.cloudConnection(for: model)?.credentialRevision
        selection.approved = [doc.id]
        selection.executionTokenLimit = limit
        let input = NewMessage(text: "Synthetic ledger question", modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection, requestID: UUID())
        _ = try await service.message(in: chat.id, input: input, deviceID: sender)
        let first = try #require(try await service.store.claimQueuedReply())
        return (service, first, model, registry, input)
    }

    @Test func restoredLegacyPinsNeverAcquireProviderDefaults() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, claim, model, registry, _) = try await cloudFixture(root)
        let state = await service.store.snapshot()
        let input = ModelContext(applicationInstructions: "Synthetic.", currentMessage: .init(role: .user, text: "Hi."))
        for purpose in [ContextPurpose.lookup, .reply] {
            let plan = ContextPlan(purpose: purpose, input: input, trace: .init())
            let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            #expect(try policy.generationBudget(for: purpose, in: state) == .providerDefault)
            #expect(try policy.generationBudget(for: .review, in: state) == .fixed)
            var legacy = state
            legacy.context.requests[claim.run.id]?.documentSequence = nil
            #expect(try policy.generationBudget(for: purpose, in: legacy) == .fixed)
        }
    }

    @Test func providerLimitStopsAtHandoffAndRetryKeepsUnknownUsage() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, first, _, registry, input) = try await cloudFixture(root)
        let task = first.run.id
        let requests = Mutex(0)
        let client = ModelClient(exchange: { request in
            let frame = requests.withLock { $0 += 1; return $0 }
            let bytes = try #require(request.httpBody)
            let json = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let rules = try #require(json["instructions"] as? String)
            let lookup = rules.contains(#"{"action":"answer"}"#)
            #expect(json["max_output_tokens"] == nil)
            #expect(lookup == (frame <= 2))
            #expect(!String(decoding: bytes, as: UTF8.self).contains("Unrequested original"))
            if frame == 1 { return HTTPPayload(statusCode: 429, body: Data()) }
            try #require(frame <= 3)
            // A received answer without usage is not a zero-token receipt.
            let text = lookup ? #"{"action":"answer"}"# : "Done."
            var payload: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]
            ]]
            if !lookup { payload["usage"] = ["input_tokens": 11, "output_tokens": 3] }
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: payload))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let status = await AgentRuntime(first, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, useLoop: true).run()
        let stopped = await service.store.snapshot()
        try #require(status == .waiting && requests.withLock { $0 } == 1)
        #expect(stopped.runs.first?.error == ModelExecutionError.rateLimited.errorDescription)
        #expect(stopped.context.traces[task] == nil && stopped.app.chats.first?.messages.count == 1)
        #expect(stopped.consumedLookups(for: task) == 1 && stopped.app.metrics.requests == 0)
        let pending = try #require(stopped.context.calls.first { $0.value.taskID == task })
        #expect(pending.value.dispatchedAt != nil && pending.value.receivedAt == nil)
        #expect(try await service.store.claimQueuedReply() == nil)
        _ = try await service.resumeTask(task)
        let next = try #require(try await service.store.claimQueuedReply())
        try #require(next.run.id == task && next.owner != first.owner)
        let resumed = await AgentRuntime(next, gateway: gateway, notifications: ReplyNotifications(),
                                         registry: registry, useLoop: true).run()
        try #require(resumed == .completed && requests.withLock { $0 } == 3)
        let loaded = try #require(try StateStore<ServerState>.readExisting(directory: root))
        let calls = loaded.context.calls.values.filter { $0.taskID == task }
        #expect(calls.count == 3 && loaded.consumedLookups(for: task) == 2)
        let original = try #require(loaded.context.calls[pending.key])
        #expect(original.attemptID == first.owner.attemptID && original.receivedAt == nil)
        let unknown = try #require(calls.first { $0.purpose == .lookup && $0.attemptID == next.owner.attemptID })
        #expect(unknown.receivedAt != nil && unknown.inputTokens == nil && unknown.outputTokens == nil)
        #expect(loaded.app.metrics.requests == 2 && loaded.app.metrics.inputTokens == 11 && loaded.app.metrics.outputTokens == 3)
        #expect(loaded.app.chats.first?.messages.map(\.text) == [input.text, "Done."])
    }

    @Test func lastAnswerIncludesRequiredReviewWithoutArithmeticOverflow() throws {
        let main = 32_768
        let review = 16_384
        let pair = main + review
        func final(_ amount: Int?) throws -> Bool {
            try ExecutionTokenUsage(limit: amount, window: main).needsFinalAnswer(reviewWindow: review)
        }
        #expect(throws: ExecutionBudgetExceeded.self) { try final(main) }
        #expect(throws: ExecutionBudgetExceeded.self) { try final(pair - 1) }
        #expect(try final(pair))
        #expect(try final(2 * pair - 1))
        #expect(try !final(2 * pair))
        #expect(try !final(nil))
        let batch = ExecutionTokenUsage(limit: 3 * pair, window: main)
        #expect(try !batch.needsFinalAnswer(reviewWindow: review, proposedCalls: 2))
        #expect(try batch.needsFinalAnswer(reviewWindow: review, proposedCalls: 3))
        #expect(try batch.needsFinalAnswer(reviewWindow: review, proposedCalls: Int.max))
        let maximum = ExecutionTokenUsage(limit: Int.max, window: Int.max - 1)
        #expect(try maximum.needsFinalAnswer(reviewWindow: 1))
        #expect(throws: ExecutionBudgetExceeded.self) { try maximum.needsFinalAnswer(reviewWindow: 2) }
        #expect(throws: ExecutionBudgetExceeded.self) { try maximum.needsFinalAnswer(reviewWindow: Int.max) }
        #expect(throws: ExecutionBudgetExceeded.self) { try maximum.needsFinalAnswer(reviewWindow: -1) }
    }

    enum BudgetCase: Sendable, CaseIterable {
        case tooSmall, oneWindow, oneTokenShort, twoWindows, incompleteReceipt, overrun
        var limit: Int {
            switch self {
            case .tooSmall: 32_767
            case .oneWindow: 32_768
            case .oneTokenShort: 65_535
            case .twoWindows, .incompleteReceipt, .overrun: 65_536
            }
        }

        var purposes: [ContextPurpose] {
            switch self {
            case .tooSmall: []
            case .oneWindow, .oneTokenShort: [.reply]
            case .twoWindows, .incompleteReceipt: [.lookup, .reply]
            case .overrun: [.lookup]
            }
        }
    }

    @Test(arguments: BudgetCase.allCases)
    func APIChargesBeforeDispatchAndSettlesOnlyCompleteUsage(_ scenario: BudgetCase) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, first, model, registry, input) = try await cloudFixture(root, limit: scenario.limit)
        let task = first.run.id
        let frames = Mutex<[ContextPurpose]>([])
        let client = ModelClient(exchange: { request in
            let bytes = try #require(request.httpBody)
            let json = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let rules = try #require(json["instructions"] as? String)
            let lookup = rules.contains(#"{"action":"answer"}"#)
            let purpose: ContextPurpose = lookup ? .lookup : .reply
            #expect(json["max_output_tokens"] as? Int == purpose.outputLimit)
            let count = frames.withLock { $0.append(purpose); return $0.count }
            try #require(count <= 2)
            let snapshot = await service.store.snapshot()
            let call = try #require(snapshot.context.calls.values.first { $0.taskID == task && $0.purpose == purpose })
            #expect(call.dispatchedAt != nil && call.receivedAt == nil && call.executionTokenReservation == 32_768)
            #expect(!String(decoding: bytes, as: UTF8.self).contains("Unrequested original"))
            let text = lookup ? #"{"action":"answer"}"# : "Done."
            var payload: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]
            ]]
            if !lookup || scenario != .incompleteReceipt {
                // Simulate provider accounting in excess of the frozen host
                // window. The overrun is real spend, never a free retry.
                let inputTokens = scenario == .overrun ? 32_766 : 11
                payload["usage"] = ["input_tokens": inputTokens, "output_tokens": 3]
            }
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: payload))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let status = await AgentRuntime(first, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, useLoop: true).run()
        let loaded = try #require(try StateStore<ServerState>.readExisting(directory: root))
        let usage = try loaded.executionTokenUsage(for: task, modelID: model.id, purpose: .reply)
        let observed = frames.withLock { $0 }
        let expected = scenario.purposes
        #expect(observed == expected && usage.calls == expected.count)
        #expect(usage.limit == scenario.limit && usage.window == 32_768)
        #expect(loaded.app.metrics.requests == expected.count)
        #expect(loaded.consumedLookups(for: task) == (expected.contains(.lookup) ? 1 : 0))
        if expected.last == .reply {
            #expect(status == .completed)
            #expect(loaded.app.chats.first?.messages.map(\.text) == [input.text, "Done."])
        } else {
            #expect(status == .waiting && loaded.runs.first?.error == ExecutionBudgetExceeded.notice)
            #expect(loaded.context.requests[task]?.needsNewApproval != true)
            #expect(loaded.app.chats.first?.messages.map(\.text) == [input.text])
            #expect(try await service.store.claimQueuedReply() == nil)
        }
        if scenario == .incompleteReceipt {
            #expect(usage.pendingCalls == 1 && usage.pendingTokens == usage.window && usage.remaining == 32_768 - 14)
            #expect(loaded.context.calls.values.first { $0.purpose == .lookup }?.receivedAt != nil)
        } else if scenario == .overrun {
            #expect(usage.pendingCalls == 0 && usage.remaining == 32_767 && !usage.fits)
        } else {
            #expect(usage.pendingCalls == 0 && usage.pendingTokens == 0)
            #expect(usage.inputTokens == 11 * expected.count && usage.outputTokens == 3 * expected.count)
            #expect(usage.remaining == scenario.limit - 14 * expected.count)
        }
    }

    @Test func racingReservationsAndLateSettlementAcrossRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, first, model, _, _) = try await cloudFixture(root, limit: 32_768 + 5)
        let task = first.run.id
        let winners = try await withThrowingTaskGroup(of: UUID?.self) { group -> [UUID] in
            for _ in 0..<2 {
                group.addTask {
                    let id = UUID()
                    do {
                        try await service.store.update { state in
                            try state.reserveCall(id, for: first, purpose: .lookup, modelID: model.id)
                            state.context.calls[id]?.dispatchedAt = .now
                        }
                        return id
                    } catch is ExecutionBudgetExceeded { return nil }
                }
            }
            var ids = [UUID]()
            for try await id in group { if let id { ids.append(id) } }
            return ids
        }
        try #require(winners.count == 1)
        let id = winners[0]
        let restarted = try await AidesService(host: service.host, cloudCatalog: { _, _ in [.init(id: "gpt-test", name: "Fixture")] })
        _ = try await restarted.resumeTask(task)
        let next = try #require(try await restarted.store.claimQueuedReply())
        try #require(next.owner != first.owner && next.run.id == task)
        let pending = await restarted.store.snapshot()
        let usage = try pending.executionTokenUsage(for: task, modelID: model.id, purpose: .reply)
        #expect(usage.pendingCalls == 1 && usage.remaining == 5 && !usage.fits)
        #expect(pending.consumedLookups(for: task) == 1)
        await #expect(throws: ExecutionBudgetExceeded.self) {
            try await restarted.store.update { state in
                try state.reserveCall(UUID(), for: next, purpose: .reply, modelID: model.id)
            }
        }
        try await restarted.store.update { state in
            for malformed in [-1, Int.max] {
                let rejected = state.receiveUsage(id, for: first.owner, inputTokens: malformed, outputTokens: 2, networkBytes: 0)
                #expect(!rejected)
            }
            let wrong = state.receiveUsage(id, for: next.owner, inputTokens: 0, outputTokens: 0, networkBytes: 0)
            #expect(!wrong && state.context.calls[id]?.receivedAt == nil)
            let received = state.receiveUsage(id, for: first.owner, inputTokens: 3, outputTokens: 2, networkBytes: 0)
            let duplicate = state.receiveUsage(id, for: first.owner, inputTokens: 0, outputTokens: 0, networkBytes: 0)
            #expect(received && !duplicate)
            let settled = try state.executionTokenUsage(for: task, modelID: model.id, purpose: .reply)
            #expect(settled.pendingCalls == 0 && settled.remaining == 32_768 && settled.fits)
            let reply = UUID()
            try state.reserveCall(reply, for: next, purpose: .reply, modelID: model.id)
            state.context.calls[reply]?.dispatchedAt = .now
            state.revise()
        }
        let saved = try #require(try StateStore<ServerState>.readExisting(directory: root))
        let spent = try saved.executionTokenUsage(for: task, modelID: model.id, purpose: .reply)
        #expect(spent.remaining == 0 && spent.pendingCalls == 1 && spent.inputTokens == 3 && spent.outputTokens == 2)
        #expect(saved.app.metrics.requests == 1 && saved.context.calls.count == 2)
        var changed = try #require(saved.context.requests[task])
        changed.selection?.executionTokenLimit = Int.max
        #expect(throws: StorageError.self) { try changed.validateExecutionTokenLimit() }
        var old = try #require(saved.context.requests[task])
        old.basis?.selectionPolicy = 3
        #expect(throws: StorageError.self) { try old.validateExecutionTokenLimit() }

        let archive = try AppJSON.decoder().decode(ServerState.self, from: saved.workspaceSnapshot())
        var rows = try saved.workspaceRows()
        var intact = archive
        try intact.restoreRows(rows)
        var missing = archive
        let replyID = try #require(saved.context.calls.first { $0.value.purpose == .reply }?.key)
        #expect(throws: StorageError.self) {
            try missing.restoreRows(rows.filter { $0.key != "call:" + replyID.uuidString })
        }
        for reservation: Int? in [nil, 1, 32_767] {
            var altered = archive
            var call = try #require(saved.context.calls[id])
            call.executionTokenReservation = reservation
            rows["call:" + id.uuidString] = try AppJSON.encoder().encode(call)
            #expect(throws: StorageError.self) { try altered.restoreRows(rows) }
        }
    }

    @Test func dedicatedReviewReservesItsExactWindowAndCannotReplay() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let window = OperationReviewRules.inputTokens + OperationReviewRules.outputTokens
        let count = OperationReviewRules.callsPerRun + 2
        let (service, claim, main, _, _) = try await cloudFixture(root, limit: window * count)
        let reviewer = UUID()
        let selected = OperationReviewerSelection(model: .qwen4B)
        let task = claim.run.id
        let operations = (0...count).map { _ in UUID() }
        @Sendable func reserve(_ index: Int, in state: inout ServerState) throws {
            let id = UUID()
            let input = OperationReviewInput(operationID: operations[index],
                fingerprint: LocalImport.digest(Data(operations[index].uuidString.utf8)),
                action: .read, target: "synthetic", impact: "none", permissionGap: "none",
                source: .model, environment: .native)
            let binding = try OperationReviewCall(id: id, owner: claim.owner, modelID: reviewer, selection: selected,
                                                  input: input, modelVersion: "fixture")
            try state.reserveOperationReview(id, owner: claim, model: reviewer, binding: binding)
        }
        try await service.store.update { state in
            for i in 0..<count { try reserve(i, in: &state) }
            try state.validateReviewCalls()
        }
        var snapshot = try #require(try StateStore<ServerState>.readExisting(directory: root))
        #expect(throws: OperationReviewError.self) { try reserve(0, in: &snapshot) }
        #expect(throws: ExecutionBudgetExceeded.self) { try reserve(count, in: &snapshot) }
        let usage = try snapshot.executionTokenUsage(for: task, modelID: main.id, purpose: .reply)
        #expect(usage.pendingCalls == count && usage.pendingTokens == count * window && usage.remaining == 0)
        #expect(snapshot.context.calls.values.allSatisfy { $0.operationReview != nil && $0.executionTokenReservation == window })
    }

    @Test func oldOperationReviewRecordsRetainOriginalQuota() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, claim, _) = try await fixture(root)
        let reviewer = UUID()
        let selected = OperationReviewerSelection(model: .qwen4B)
        var state = await service.store.snapshot()
        state.context.requests[claim.run.id]?.basis?.selectionPolicy = 3
        state.context.requests[claim.run.id]?.basis?.ordinaryToolsVersion = 1
        func reserve(in state: inout ServerState) throws {
            let id = UUID()
            let input = OperationReviewInput(operationID: UUID(), fingerprint: LocalImport.digest(Data(id.uuidString.utf8)),
                action: .read, target: "synthetic", impact: "none", permissionGap: "none", source: .model, environment: .native)
            let binding = try OperationReviewCall(id: id, owner: claim.owner, modelID: reviewer, selection: selected,
                                                  input: input, modelVersion: "fixture")
            try state.reserveOperationReview(id, owner: claim, model: reviewer, binding: binding)
        }
        // Represent already-confirmed old receipts directly in memory. An
        // actual handoff still requires a current grant before reservation.
        for _ in 0..<OperationReviewRules.callsPerRun { try reserve(in: &state) }
        try state.validateReviewCalls()
        #expect(throws: OperationReviewError.self) { try reserve(in: &state) }
        #expect(state.context.calls.count == OperationReviewRules.callsPerRun)
    }

    @Test func longEvidenceAndProgressSurviveRestartWithoutRenewingOrDroppingCharges() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, old, model) = try await fixture(root)
        let task = old.run.id
        let steps = 160
        let calls = (0..<steps).map { _ in UUID() }
        try await service.store.update { state in
            for id in calls {
                try state.reserveCall(id, for: old, purpose: .lookup, modelID: model.id)
                state.context.calls[id]?.dispatchedAt = .now
                let tokens: Int? = id == calls.first ? nil : 2
                let result = CallResult(id: id, output: .init(text: "unused", inputTokens: tokens, outputTokens: 1))
                let received = state.receive(result, for: old.owner)
                let duplicate = state.receive(result, for: old.owner)
                try #require(received)
                #expect(!duplicate)
            }
            state.revise()
        }
        let pin = try #require(await service.store.snapshot().context.requests[task])
        let reads: [VerifiedEvidence.Read] = try (0..<(steps * 3)).map { index in
            let lookup = Lookup(op: .search_memory, handle: nil, query: "PRIVATE-LITERAL-\(index)", filter: nil)
            return .init(operation: lookup.op, target: nil, fingerprint: try lookup.key(for: nil),
                         outcome: .noMatch, points: [])
        }
        var saved = TaskCheckpoint(claim: old, step: steps)
        saved.accounted = steps
        saved.device = pin.deviceID
        saved.decision = AgentLoop()
        saved.evidence = try VerifiedEvidence(pin, consulted: [], operations: reads)
        let encoded = try AppJSON.encoder().encode(saved)
        try #require(encoded.count > 65_536)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("PRIVATE-LITERAL"))
        for step in 0..<(steps - 1) {
            _ = try await service.store.recordProgress(old, stepID: UUID(), expectedStep: step, phase: .searching)
        }
        let transition = UUID()
        let event = try await service.store.recordProgress(old, stepID: transition, expectedStep: steps - 1,
            phase: .gap, verified: 1_025, missing: 1_026, checkpoint: saved)
        let replay = try await service.store.recordProgress(old, stepID: transition, expectedStep: steps - 1,
            phase: .gap, verified: 1_025, missing: 1_026, checkpoint: saved)
        #expect(event.sequence == replay.sequence && event.verified == 1_025 && event.missing == 1_026)
        await #expect(throws: ObsoleteAttempt.self) {
            try await service.store.recordProgress(old, stepID: UUID(), expectedStep: steps, phase: .gap, missing: -1)
        }

        let restarted = try await AidesService(host: service.host)
        _ = try await restarted.resumeTask(task)
        let active = try #require(try await restarted.store.claimQueuedReply())
        try #require(active.owner != old.owner && active.run.id == task)
        let checkpoint = try await restarted.store.inspect { state, tx in
            try TaskLedger(tx).resumeCheckpoint(active, in: state)
        }
        let recovered = try #require(checkpoint)
        let latest = await restarted.store.snapshot()
        let current = try #require(latest.context.requests[task])
        let savedEvidence = try #require(recovered.evidence)
        let evidence = try savedEvidence.checked(for: current)
        #expect(recovered.attempt == old.owner.attemptID && recovered.step == steps)
        #expect(recovered.accounted == steps && latest.consumedLookups(for: task) == steps)
        #expect(evidence.operations.map(\.fingerprint) == reads.map(\.fingerprint))
        #expect(latest.app.metrics.requests == steps && latest.app.metrics.inputTokens == (steps - 1) * 2)
        #expect(latest.app.metrics.outputTokens == steps && latest.context.calls[calls[0]]?.inputTokens == nil)
        try await restarted.store.update { state in
            try state.reserveCall(UUID(), for: active, purpose: .lookup, modelID: model.id)
        }
        #expect(await restarted.store.snapshot().consumedLookups(for: task) == steps + 1)
        await #expect(throws: ObsoleteAttempt.self) {
            try await restarted.store.recordProgress(old, stepID: UUID(), expectedStep: 0, phase: .verified)
        }
        _ = try await restarted.store.recordProgress(active, stepID: UUID(), expectedStep: 0, phase: .searching)
        _ = try await restarted.cancelTask(task)
        let removed = try await restarted.store.inspect { _, tx in try TaskLedger(tx).checkpoint(active) }
        #expect(removed == nil)
    }

    @Test func hostActionsPermitSameAttemptLookupButNoUncertainReplay() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, claim, model) = try await fixture(root, pairedHost: true)
        let task = claim.run.id
        try await service.store.update { state in
            for _ in 0..<26 {
                let id = UUID()
                try state.reserveCall(id, for: claim, purpose: .reply, modelID: model.id)
                state.context.calls[id]?.dispatchedAt = .now
                let result = CallResult(id: id, output: .init(text: "synthetic", inputTokens: 1, outputTokens: 2))
                let received = state.receive(result, for: claim.owner)
                try #require(received)
            }
            // Simulate the durable handoff marker, never an actual command.
            state.context.requests[task]?.hostActionAttempt = claim.owner.attemptID
            let lookup = UUID()
            try state.reserveCall(lookup, for: claim, purpose: .lookup, modelID: model.id)
            state.context.calls[lookup]?.dispatchedAt = .now
            state.revise()
        }
        var changed = await service.store.snapshot()
        changed.context.requests[task]?.hostActionAttempt = UUID()
        for purpose in [ContextPurpose.lookup, .reply] {
            let refused = UUID()
            #expect(throws: ApprovalExpired.self) {
                try changed.reserveCall(refused, for: claim, purpose: purpose, modelID: model.id)
            }
            #expect(changed.context.calls[refused] == nil)
        }
        let restarted = try await AidesService(host: service.host)
        let snapshot = await restarted.store.snapshot()
        #expect(snapshot.retryRequiresNewMessage(task))
        #expect(snapshot.consumedLookups(for: task) == 1 && snapshot.app.metrics.requests == 26)
        #expect(snapshot.context.calls.values.filter { $0.taskID == task && $0.receivedAt == nil }.count == 1)
        await #expect(throws: (any Error).self) { try await restarted.resumeTask(task) }
        #expect(try await restarted.store.claimQueuedReply() == nil)
        #expect(await restarted.store.snapshot().context.calls.count == 27)
    }

    @Test func onlyTheExactPendingWorkerReleasesTheForeground() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, claim, model) = try await fixture(root, pairedHost: true)
        let owner = claim.owner
        let pin = try #require(await service.store.snapshot().context.requests[owner.taskID])
        let offer = try #require(pin.ordinaryHostOffer)
        let otherChat = Chat(title: "Unrelated", role: .task)
        try await service.store.update { state in state.app.chats.append(otherChat); state.revise() }
        let message = NewMessage(text: "Unrelated question", modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: otherChat.id, input: message, deviceID: pin.deviceID)
        var state = await service.store.snapshot()
        let premature = try state.claimReply(parked: [owner])
        #expect(premature == nil)
        let access = try #require(AgentToolAccess(ordinary: offer))
        let text = #"{"action":"search_web","query":"synthetic"}"#
        let action = try AgentHostAction(text, access: access)
        let call = UUID()
        try state.reserveCall(call, for: claim, purpose: .reply, modelID: model.id)
        state.context.calls[call]?.dispatchedAt = .now
        let result = CallResult(id: call, output: .init(text: text, inputTokens: 2, outputTokens: 1))
        let received = state.receive(result, for: owner)
        try #require(received)
        let prompt = AgentActionPrompt(task: owner.taskID, action: action.kind.rawValue, value: action.value,
            offset: nil, offer: offer, modelID: model.id, attempt: owner.attemptID)
        _ = try state.beginHostReview(prompt, owner: owner, call: call, action: action)
        for wrong in [
            AttemptToken(workspaceID: UUID(), taskID: owner.taskID, attemptID: owner.attemptID),
            AttemptToken(workspaceID: owner.workspaceID, taskID: UUID(), attemptID: owner.attemptID),
            AttemptToken(workspaceID: owner.workspaceID, taskID: owner.taskID, attemptID: UUID())
        ] {
            let unexpected = try state.claimReply(parked: [wrong])
            #expect(unexpected == nil)
        }
        var expired = state
        expired.expireHostReview(task: owner.taskID)
        let noLongerPending = try expired.claimReply(parked: [owner])
        #expect(noLongerPending == nil)
        let next = try state.claimReply(parked: [owner])
        #expect(next?.chatID == otherChat.id)
        #expect(state.context.calls.count == 1 && state.app.metrics.requests == 1)
    }

    @Test func retryAtTheSameStepCannotResignReplacedEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, old, _) = try await fixture(root)
        let task = old.run.id
        _ = try await service.store.recordProgress(old, stepID: UUID(), expectedStep: 0, phase: .searching,
            checkpoint: TaskCheckpoint(claim: old, step: 1))
        let restarted = try await AidesService(host: service.host)
        _ = try await restarted.resumeTask(task)
        let active = try #require(try await restarted.store.claimQueuedReply())
        try await restarted.store.auxiliary { state, tx in
            let ledger = TaskLedger(tx)
            var saved = try #require(try ledger.resumeCheckpoint(active, in: state))
            saved.accounted = 1
            let bytes = try ledger.encoder.encode(saved)
            try tx.write("UPDATE sync_v1_checkpoint SET payload=? WHERE task=?", [.blob(bytes), .id(task)])
        }
        // Reaching step 1 again without new evidence must not bless the bytes
        // already on disk. Only a new checkpoint may change its digest.
        _ = try await restarted.store.recordProgress(active, stepID: UUID(), expectedStep: 0, phase: .searching)
        await #expect(throws: CheckpointError.self) {
            try await restarted.store.inspect { state, tx in try TaskLedger(tx).resumeCheckpoint(active, in: state) }
        }
    }
}
