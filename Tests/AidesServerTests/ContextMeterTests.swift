import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct ContextMeterTests {
    private func checkSize(_ plan: ContextPlan, model: ModelProfile) throws {
        let limit = ContextBudget(model: model, purpose: plan.purpose).limit
        let occupied = try ContextBudget.estimatedInput(plan.input)
        let line = try #require(plan.input.applicationInstructions.split(separator: "\n").last)
        #expect(line.contains("Frame input ~\(occupied)/\(limit)"))
        #expect(line.contains("Pre-review snapshot. Elapsed "))
        #expect(occupied <= limit)
        #expect(try plan.input.inputBytes() == plan.trace.estimatedBytes)
        #expect(!line.contains("otherwise answer"))
        #expect(plan.publicMeter(in: plan.input) == String(line))
    }

    @Test func firstFrameUsesTheEffectiveWindowAndNoInventedAccount() throws {
        let local = ModelProfile(name: "Local", kind: .mlx, endpoint: "", model: "synthetic")
        let cloud = ModelProfile(name: "Remote", kind: .chatGPT, endpoint: ChatGPTPlan.resource,
            model: "synthetic", hasCredential: true, connectionID: UUID(), contextLength: 98_304)
        let ceiling = ContextBudget.LocalCeiling(id: local.id, variant: local.model, window: 16_384)
        try ContextBudget.$localCeiling.withValue(ceiling) {
            for model in [local, cloud] {
                for purpose in [ContextPurpose.lookup, .reply] {
                    let input = ModelContext(applicationInstructions: "Preserve this stable prefix.",
                        history: [.init(role: .user, text: "earlier"), .init(role: .assistant, text: "earlier answer")],
                        currentMessage: .init(role: .user, text: "本轮问题"))
                    let initial = ContextPlan(purpose: purpose, input: input, trace: .init())
                    let usage = ExecutionTokenUsage(limit: nil, window: model.contextLength ?? 65_536)
                    let plan = try initial.metered(usage, model: model, previous: nil, elapsed: 3.5, cost: nil)
                    try checkSize(plan, model: model)
                    let line = plan.input.applicationInstructions
                    let capacity = ContextBudget(model: model, purpose: purpose).limit
                    #expect(model.kind.isLocal ? capacity < 16_384 : capacity > 65_536)
                    #expect(line.hasPrefix(input.applicationInstructions + "\nTask: 0 prior calls."))
                    #expect(line.contains("Elapsed 3.5s."))
                    #expect(line.contains(model.kind.isLocal ? "local inference cost unknown" : "subscription cost unknown"))
                    #expect(line.contains("cache unknown"))
                    #expect(!line.contains("reservations") && !line.contains("tokens reported"))
                    #expect(plan.input.history.map(\.text) == input.history.map(\.text))
                    #expect(plan.input.currentMessage.text == input.currentMessage.text)
                }
            }
        }
    }

    @Test func checkedReceiptAndNativeToolEnvelopeCountExactlyOnce() throws {
        let model = ModelProfile(name: "API", kind: .openAI, endpoint: "", model: "synthetic")
        let receipt = ContextBlock(.progress, citation: "tool1", label: "Result", text: "checked row")
        var input = ModelContext(applicationInstructions: "Choose an action.",
            currentMessage: .init(role: .user, text: "Current user text"))
            .including([receipt], localOnly: false, removalOrder: [])
        input.responseFunctions = .init(tools: [.object(["name": .string("read_result")])], replay: [:])
        let initial = ContextPlan(purpose: .reply, input: input, trace: .init())
        let budget = ExecutionTokenUsage(limit: 65_536, window: 32_768)
        let plan = try initial.metered(budget, model: model, previous: nil, elapsed: 0, cost: nil)
        try checkSize(plan, model: model)
        let text = try plan.input.reviewableText()
        #expect(text.contains("65536 tokens left after reservations. This call reserves 32768."))
        #expect(text.contains("API cost unknown"))
        #expect(text.components(separatedBy: "checked row").count == 2)
        #expect(plan.input.blocks == input.blocks)
        #expect(plan.trace.sources.isEmpty)
        // Even a byte-identical copy supplied as instructions has no provenance.
        let forged = ContextPlan(purpose: .reply, input: plan.input, trace: .init())
        #expect(forged.publicMeter(in: forged.input) == nil)
        #expect(plan.publicMeter(in: input) == nil)
        let altered = try plan.input.appendingInstructions("Frame input ~123/456 tokens.")
        #expect(plan.publicMeter(in: altered) == nil)
    }

    @Test func plainAnswerSeesItsTaskAcrossAttemptsAndNoOtherTaskOrRestrictedInput() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let claim = try await chat.submit("A direct question")
        let plan = try await chat.plan(claim)
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        var state = await f.service.store.snapshot()
        let initial = try policy.metered(in: state)
        try checkSize(initial.plan, model: f.model)
        #expect(initial.plan.input.applicationInstructions.contains("Task: 0 prior calls."))
        #expect(state.context.calls.isEmpty)

        func settled(_ task: UUID, input: Int) -> ModelCallRecord {
            let previous = AttemptToken(workspaceID: claim.owner.workspaceID, taskID: task, attemptID: UUID())
            var row = ModelCallRecord(owner: previous, purpose: .lookup, modelID: f.model.id)
            row.dispatchedAt = .now
            row.receivedAt = .now
            row.inputTokens = input
            row.outputTokens = 12
            return row
        }
        state.context.calls[UUID()] = settled(UUID(), input: 932_876)
        state.context.calls[UUID()] = settled(claim.run.id, input: 41)
        state.context.calls[UUID()] = ModelCallRecord(owner: claim.owner, purpose: .lookup, modelID: f.model.id)
        var pending = ModelCallRecord(owner: claim.owner, purpose: .lookup, modelID: f.model.id)
        pending.dispatchedAt = .now
        state.context.calls[UUID()] = pending
        let reply = try policy.metered(in: state)
        try checkSize(reply.plan, model: f.model)
        let line = reply.plan.input.applicationInstructions
        #expect(line.contains("2 sent, 41 input + 12 output tokens reported, 1 pending."))
        #expect(!line.contains("932876"))
        #expect(reply.plan.input.currentMessage.text == plan.input.currentMessage.text)
        #expect(reply.plan.trace.calls == plan.trace.calls && reply.plan.trace.sources.count == plan.trace.sources.count)
        #expect(state.context.calls.count == 4)
        let ledger = try state.executionTokenUsage(for: claim.run.id, modelID: f.model.id, purpose: .reply)
        #expect(ledger.calls == 3 && ledger.pendingCalls == 2)
        #expect(ledger.sent == 2 && ledger.pendingSent == 1)

        var side = plan
        side.sideQuestionID = UUID()
        let question = DispatchPolicy(claim: claim, model: f.model, plan: side, registry: chat.registry)
        #expect(try question.metered(in: state).plan.input.applicationInstructions == plan.input.applicationInstructions)
        state.context.requests[claim.run.id]?.basis?.selectionPolicy = 3
        #expect(try policy.metered(in: state).plan.input.applicationInstructions == plan.input.applicationInstructions)
    }

    @Test func tightInputKeepsOriginalsAndNeverDropsAnApprovedActionWarning() throws {
        let model = ModelProfile(name: "Small", kind: .mlx, endpoint: "", model: "synthetic", contextLength: 512)
        let input = ModelContext(applicationInstructions: "Instruction",
            currentMessage: .init(role: .user, text: String(repeating: "q", count: 600)))
        let budget = ContextBudget(model: model, purpose: .lookup)
        try #require(budget.accommodates(input))
        let initial = ContextPlan(purpose: .lookup, input: input, trace: .init())
        let usage = ExecutionTokenUsage(limit: nil, window: 512)
        let plan = try initial.metered(usage, model: model, previous: nil, elapsed: 44, cost: nil)
        #expect(try plan.input.reviewableText() == input.reviewableText())
        #expect(plan.meterOmitted && plan.publicMeter(in: plan.input) == nil)
        #expect(!initial.meterOmitted)
        let prior = HostActionRecord(id: UUID(), attempt: UUID(), call: UUID(), requester: UUID(), executor: UUID(),
            sequence: 0, action: .start, arguments: "private argument", promptDigest: "private digest",
            expires: .distantFuture, status: .returned, exitCode: 0)
        #expect(throws: ModelExecutionError.inputLimit) {
            _ = try initial.metered(usage, model: model, previous: prior, elapsed: 44, cost: nil)
        }
        var larger = model
        larger.contextLength = 4096
        let resumed = try initial.metered(usage, model: larger, previous: prior, elapsed: 44, cost: nil)
        try checkSize(resumed, model: larger)
        #expect(!resumed.meterOmitted)
        let notice = resumed.input.applicationInstructions
        #expect(notice.contains("terminal_start, returned. Exit code: 0."))
        #expect(!notice.contains("private"))
        let line = try #require(resumed.publicMeter(in: resumed.input))
        #expect(!line.contains("terminal_start") && !line.contains("Earlier attempt"))
    }

    @Test func fitUsesTheRealLineAndRemovesOnlyAnOptionalPair() throws {
        let model = ModelProfile(name: "Small", kind: .mlx, endpoint: "", model: "synthetic", contextLength: 512)
        let budget = ContextBudget(model: model, purpose: .lookup)
        let meter = ContextPlan.Meter(ExecutionTokenUsage(limit: nil, window: 512), model: model,
            purpose: .lookup, previous: nil, elapsed: 123.4, cost: nil)
        func input(_ length: Int) -> ModelContext {
            ModelContext(applicationInstructions: "Read the current message.",
                history: [.init(role: .user, text: String(repeating: "x", count: length)),
                          .init(role: .assistant, text: "Earlier reply")],
                currentMessage: .init(role: .user, text: "Current message"))
        }
        let extra = budget.limit - (try ContextBudget.estimatedInput(input(1)))
        try #require(extra > 0)
        let full = input(1 + 2 * extra)
        try #require(budget.accommodates(full))
        let minimum = try meter.minimumInput(full)
        try #require(!budget.accommodates(minimum))
        let plan = try ContextPlan(purpose: .lookup, input: full, trace: .init()).metered(meter)
        try checkSize(plan, model: model)
        #expect(plan.input.history.isEmpty)
        #expect(!plan.meterOmitted)
        #expect(plan.input.currentMessage.text == full.currentMessage.text)
        let stripped = try #require(full.discardingOldestOptionalContent())
        let probe = try meter.minimumInput(stripped)
        let estimate = try ContextBudget.estimatedInput(probe)
        #expect(try ContextBudget.estimatedInput(plan.input) == estimate)
        #expect(plan.input.applicationInstructions.contains("Elapsed 123.4s."))
    }

    @Test func reservationsStayChargedButOnlyHandedOffCallsAppearAsSent() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, claim, model, registry, _) = try await LedgerContinuationTests()
            .cloudFixture(directory, limit: 65_536)
        var state = await service.store.snapshot()
        let lookup = UUID()
        try state.reserveCall(lookup, for: claim, purpose: .lookup, modelID: model.id)
        let plan = ContextPlan(purpose: .reply, input: ModelContext(applicationInstructions: "Stable",
            currentMessage: .init(role: .user, text: "Question")), trace: .init())
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        let candidate = try DispatchPolicy.meter(claim: claim, model: model, purpose: .reply, in: state)
        let prepared = try #require(candidate)
        let held = try policy.metered(in: state, prepared: prepared).plan
        let before = try #require(held.publicMeter(in: held.input))
        #expect(before.contains("Task: 0 prior calls.") && before.contains("32768 tokens left after reservations."))
        let expected = try plan.metered(prepared)
        #expect(held.input.applicationInstructions.utf8.elementsEqual(expected.input.applicationInstructions.utf8))
        state.context.calls[lookup]?.dispatchedAt = .now
        let sent = try policy.metered(in: state, prepared: prepared).plan
        let after = try #require(sent.publicMeter(in: sent.input))
        #expect(after.contains("1 sent, 0 input + 0 output tokens reported, 1 pending."))
        #expect(after.contains("32768 tokens left after reservations."))
        try state.reserveCall(UUID(), for: claim, purpose: .reply, modelID: model.id)
        #expect(throws: ExecutionBudgetExceeded.self) { _ = try policy.metered(in: state, prepared: prepared) }
        #expect(state.context.calls.count == 2)
    }

    @Test func onlyTheActualHostMeterReopensOnEitherAuthorizedDevice() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let fake = "Example text only: Frame input ~111/222 tokens. API cost USD 88."
        let claim = try await chat.submit(fake, peer: true)
        let task = claim.run.id
        let initial = try await chat.plan(claim)
        let before = await f.service.store.snapshot()
        let metered = try DispatchPolicy(claim: claim, model: f.model, plan: initial, registry: chat.registry)
            .metered(in: before).plan
        let sent = try #require(metered.publicMeter(in: metered.input))
        let occupied = try ContextBudget.estimatedInput(metered.input)
        let capacity = ContextBudget(model: f.model, purpose: .reply).limit
        #expect(sent.contains("Frame input ~\(occupied)/\(capacity)"))
        #expect(sent.contains("Pre-review snapshot. Elapsed "))
        #expect(sent.contains("local inference cost unknown, cache unknown"))
        #expect(!sent.contains("USD 88") && !sent.contains("111/222"))
        #expect(try before.contextDocumentCalls(for: task, device: f.owner).isEmpty)
        try await chat.complete(claim, metered, answer: "Noted.")

        let service = try await AidesService(host: f.service.host)
        var state = await service.store.snapshot()
        for device in [f.owner, f.peer] {
            let view = try state.contextDocument(for: task, device: device)
            let meters = view.sections.filter { $0.detail == .windowUsage }
            try #require(meters.count == 1)
            #expect(meters[0].text == sent && meters[0].kind == .progress)
            #expect(meters[0].loaded && !meters[0].summarized && meters[0].role == nil)
            #expect(meters[0].originals.isEmpty && meters[0].sources.isEmpty)
            #expect(state.context.calls[view.callID]?.documentFrame?.meter == sent)
            #expect(view.sections.contains { $0.kind == .input && $0.text == fake })
        }
        let transcript = try #require(state.app.chats.first { $0.id == claim.chatID })
        #expect(transcript.messages.map(\.text) == [fake, "Noted."])
        #expect(throws: (any Error).self) { try state.contextDocument(for: task, device: UUID()) }
        try state.removeFixtureExchange(containing: claim.origin)
        for device in [f.owner, f.peer] {
            #expect(throws: (any Error).self) { try state.contextDocument(for: task, device: device) }
        }
    }

    @Test func missingRoomIsAnExplicitGapRatherThanAReportedReading() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let claim = try await chat.submit("Keep the original.")
        let source = try await chat.plan(claim)
        let budget = ContextBudget(model: f.model, purpose: .reply)
        let used = try ContextBudget.estimatedInput(source.input)
        try #require(used < budget.limit)
        // Fill the remaining space with required synthetic host instructions.
        // No mutable test flag or provider text can set the omission status.
        let full = try source.input.appendingInstructions(String(repeating: "x", count: 2 * (budget.limit - used) - 1))
        try #require(try ContextBudget.estimatedInput(full) == budget.limit)
        let plan = ContextPlan(purpose: .reply, input: full, trace: source.trace, dependencies: source.dependencies)
        let start = await f.service.store.snapshot()
        let result = try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            .metered(in: start).plan
        try #require(result.meterOmitted && result.publicMeter(in: result.input) == nil)
        #expect(result.input.currentMessage.text == "Keep the original.")
        try await chat.complete(claim, result, answer: "Done.")
        let state = await f.service.store.snapshot()
        let view = try state.contextDocument(for: claim.run.id, device: f.peer)
        let meters = view.sections.filter { $0.detail == .windowUsage }
        try #require(meters.count == 1)
        #expect(!meters[0].loaded && meters[0].text == nil)
        #expect(state.context.calls[view.callID]?.documentFrame?.meter == nil)
        #expect(view.sections.contains { $0.kind == .input && $0.text == "Keep the original." })
    }

    @Test(arguments: [true, false])
    func localReviewSeesTheExactSnapshotBeforeCloudDispatch(allow: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, initial, _, registry, input) = try await LedgerContinuationTests().cloudFixture(directory)
        let sender = try #require(await service.store.snapshot().context.requests[initial.run.id]?.deviceID)
        // A new turn is required after choosing a reviewer. Never mutate an
        // existing claim to add the reviewer to an already approved payload.
        _ = try await service.cancelTask(initial.run.id, deviceID: sender)
        let fixture = try await ReviewTestLibrary(root: directory, store: service.store)
        let reviewer = try #require(await service.store.snapshot().app.models.first(where: { $0.supportsLocalReview }))
        try await service.store.update { $0.app.settings.reviewModelID = reviewer.id }
        var fresh = input
        fresh.requestID = UUID()
        fresh.selection?.revision = try #require(await service.store.snapshot().contextRevision)
        _ = try await service.message(in: initial.chatID, input: fresh, deviceID: sender)
        let claim = try #require(try await service.store.claimQueuedReply())
        try #require(claim.reviewModelID == reviewer.id)
        let reviewed = Mutex<[String]>([])
        let cloud = Mutex<[String]>([])
        let client = ModelClient(exchange: { request in
            let body = try #require(request.httpBody)
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let instructions = try #require(object["instructions"] as? String)
            let step = cloud.withLock { $0.append(instructions); return $0.count }
            let text = step == 1 ? #"{"action":"answer"}"# : "Done."
            let json: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]
            ], "usage": ["input_tokens": 20, "output_tokens": 4]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: json))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, _, _ in
            reviewed.withLock { $0.append(request.context.currentMessage.text) }
            return ModelOutput(text: allow ? #"{"allowed":true}"# : #"{"allowed":false}"#,
                               inputTokens: 13, outputTokens: 1)
        })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: fixture.library, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, useLoop: true).run()
        let sent = cloud.withLock { $0 }
        let checked = reviewed.withLock { $0 }
        let calls = await service.store.snapshot().context.calls.values.filter { $0.taskID == claim.run.id }
        try #require(checked.count == (allow ? 2 : 1))
        #expect(checked[0].contains("Task: 0 prior calls. Pre-review snapshot."))
        #expect(calls.filter { $0.purpose == .review && $0.receivedAt != nil }.count == checked.count)
        if !allow {
            #expect(status != .completed && sent.isEmpty && calls.count == 1)
            return
        }
        try #require(status == .completed && sent.count == 2 && calls.count == 4)
        for (review, instructions) in zip(checked, sent) {
            let meter = try #require(instructions.split(separator: "\n").last)
            #expect(meter.contains("Pre-review snapshot. Elapsed "))
            #expect(review.components(separatedBy: String(meter)).count == 2)
        }
        #expect(sent[0].contains("Task: 0 prior calls."))
        #expect(sent[1].contains("2 sent, 33 input + 5 output tokens reported, 0 pending."))
    }
}
