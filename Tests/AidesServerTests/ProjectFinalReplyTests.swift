import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer
#if canImport(MLX)
import enum MLXLMCommon.Generation
#endif

struct ProjectFinalReplyTests {
    @Test func projectCheckpointDoesNotAuthorizeLookup() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let binding = try #require(await store.snapshot().chatState.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true)
        let input = NewMessage(text: "Check the project.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, operation: intent)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await store.claimQueuedReply())
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        try #require(pin.projectWork != nil && !pin.explicitLookup(local: true) && !pin.permitsSubagents)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let latest = fixedState(state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: .init(workspace: f.service.host.directory), base: base, recovering: true)
        let empty = try turn.evidence()
        try await turn.restore(empty, latest: latest)
        #expect(!turn.needsLookup && turn.consulted.isEmpty)

        let dependency = try VerifiedEvidence(pin, consulted: [.historyAvailable], operations: [])
        await #expect(throws: StorageError.self) {
            try await turn.restore(dependency, latest: latest)
        }
        let read = VerifiedEvidence.Read(operation: .search_history, target: nil,
            fingerprint: "unapproved", outcome: .noMatch, points: [])
        let attempted = try VerifiedEvidence(pin, consulted: [], operations: [read])
        await #expect(throws: CheckpointError.self) {
            try await turn.restore(attempted, latest: latest)
        }
        #expect(!turn.needsLookup && turn.consulted.isEmpty)
        #expect(await store.snapshot().context.calls.isEmpty)
    }

    @Test func aLiteralEchoIsNotAnInstructionToGuessAShortAnswer() throws {
        func make(_ text: String, _ purpose: ContextPurpose = .reply) -> ContextPlan {
            .init(purpose: purpose, input: .init(applicationInstructions: "Test",
                currentMessage: .init(role: .user, text: text)), trace: .init())
        }
        for text in ["只回复 COPY。", "Reply only with PING.", "请仅输出「确认收到」。", "Respond with “ready”."] {
            #expect(!make(text).prefersDirectLocalResponse)
            #expect(!make(text, .lookup).prefersDirectLocalResponse)
        }
        for text in ["只回复数字。", "请解方程，只回复结果。", "Reply only with the winning number.",
                     "If approved, respond with YES.", "他写了‘只回复 COPY。’请评论。",
                     "What's next?", "Briefly explain your reasoning.", "只输出这张表里的编号。"] {
            #expect(!make(text).prefersDirectLocalResponse)
        }
        let updated = try make("只回复 COPY。").input.addingUserUpdates(["请接着比较两份意见。"])
        #expect(!ContextPlan(purpose: .reply, input: updated, trace: .init()).prefersDirectLocalResponse)
    }

    @Test(arguments: [true, false])
    func verifiedProjectSurvivesMissingFinalAnswer(_ limit: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let local = try await ReviewTestLibrary(root: f.root, store: store)
        let app = await store.snapshot().chatState
        let binding = try #require(app.projects.first?.checkBinding)
        let model = try #require(app.models.first { $0.kind == .mlx && $0.canRun })
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                #expect(request.localDraft == nil)
                #expect(request.prefersDirectLocalResponse)
                #if canImport(MLX)
                let events = AsyncStream<Generation> { stream in
                    stream.yield(.reasoning("hidden project fixture"))
                    stream.yield(.info(.init(promptTokenCount: 317, generationTokenCount: 83,
                                             promptTime: 0, generationTime: 0, stopReason: limit ? .length : .stop)))
                    stream.finish()
                }
                return try await MLXRuntime.consume(events, worker: Task {}, request: request, promptTokens: 317) { text in
                    Issue.record("A reasoning-only stream has no preview")
                    await emit(text)
                }
                #else
                throw limit ? ModelExecutionError.outputLimit : ModelExecutionError.unexpectedResponse
                #endif
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: local.library, client: client)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true, report: "private-check.md")
        let input = NewMessage(text: "Run check.sh and create private-check.md", modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, operation: intent)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let task = try #require(await store.snapshot().runs.first?.id)
        func advance() async throws -> WorkStatus {
            let claim = try #require(try await store.claimQueuedReply())
            try #require(claim.run.id == task)
            return await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: f.service.host.directory), useLoop: true).run()
        }
        var issued = [OperationDecision]()
        for action in [ProjectAction.validate, .createReport] {
            try #require(try await advance() == .waiting)
            let review = try await f.service.operationDetails(task, device: f.peer)
            let entry = try #require(review.entries.last)
            try #require(entry.action == action && entry.status == .pending)
            #expect(!String(decoding: try AppJSON.encoder().encode(review), as: UTF8.self).contains("finalReplyLimited"))
            let approval = OperationDecision(id: entry.id, fingerprint: entry.fingerprint,
                sequence: try #require(review.sequence), approve: true)
            issued.append(approval)
            _ = try await f.service.decide(task, input: approval, device: f.peer)
        }
        try #require(try await advance() == .failed)
        let report = f.folder.appending(path: "private-check.md")
        let data = try Data(contentsOf: report)
        let initial = await store.snapshot()
        let run = try #require(initial.runs.first)
        #expect(initial.app.chats.first?.messages.map(\.role) == [.user])
        let reopened = try await AidesService(host: f.service.host)
        let persisted = await reopened.store.snapshot()
        let calls = persisted.context.calls.values.filter { $0.taskID == task && $0.purpose == .reply }
        try #require(calls.count == 1)
        let call = try #require(calls.first)
        #expect(call.dispatchedAt != nil)
        #if canImport(MLX)
        #expect(call.receivedAt != nil && call.inputTokens == 317 && call.outputTokens == 83)
        #expect(persisted.app.metrics.requests == 1 && persisted.app.metrics.inputTokens == 317)
        #expect(persisted.app.metrics.outputTokens == 83 && persisted.app.metrics.networkBytes == 0)
        #else
        // A transport error with no completion must leave the reservation unpriced.
        #expect(call.receivedAt == nil && call.inputTokens == nil && call.outputTokens == nil)
        #endif
        let page = try await reopened.taskProgress(task, after: 0, deviceID: f.peer)
        let event = try #require(page.summary)
        try #require(event.status == .failed)
        let summary = try #require(await reopened.store.snapshot().chatState(for: f.peer).tasks.first { $0.id == task })
        for item in [summary, try #require(summary.projected(for: event))] {
            #expect(item.hasOperations == true && item.status == .failed)
            #expect(item.error != nil && item.error != run.error)
        }
        for compact in [true, false] {
            let view = try await reopened.operationDetails(task, device: f.peer, summaryOnly: compact, explicitReview: !compact)
            let plan = try #require(view.plan)
            try #require(plan.steps.count == 4 && plan.steps.allSatisfy { $0.status == .verified })
            #expect(plan.steps.first(where: { $0.action == .validate })?.exitCode == 0)
            let encoded = try AppJSON.encoder().encode(plan)
            let fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect((fields["finalReplyLimited"] as? Bool) == (limit ? true : nil))
            #expect(view.entries.count == (compact ? 0 : 4))
            for secret in ["private-check.md", f.folder.path, "fingerprint", "scriptDigest"] {
                #expect(!String(decoding: encoded, as: UTF8.self).contains(secret))
            }
        }
        await #expect(throws: (any Error).self) {
            try await reopened.resumeTask(task, after: event.sequence, deviceID: f.peer)
        }
        for decision in issued {
            await #expect(throws: (any Error).self) {
                try await reopened.decide(task, input: decision, device: f.peer)
            }
        }
        #expect(try await reopened.store.claimQueuedReply() == nil)
        #expect(try Data(contentsOf: report) == data)
        let reserved = try await reopened.store.inspect { state, tx in
            try TaskLedger(tx).operations(run, in: state).reservedSeconds
        }
        #expect(reserved == 15)
        _ = try await reopened.setFolder(f.project.id, change: .init(remove: binding.id), device: f.owner)
        await #expect(throws: (any Error).self) {
            try await reopened.operationDetails(task, device: f.peer, summaryOnly: true)
        }
    }
}
