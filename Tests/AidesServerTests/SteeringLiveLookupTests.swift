#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Amend a reply after its first real page was admitted, dispatched and
/// delivered. Only the local model is substituted. The same two installations
/// use the same column and record names, but carry different values.
struct SteeringLiveLookupTests {
    enum Update: CaseIterable, Sendable { case read, answer, cancel }

    @Test(arguments: Update.allCases)
    func amendAfterFittedPage(_ choice: Update) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let goal = "Check the Harbor Index note for North."
        let amendment = "Instead check the Harbor Index note for East."
        let (seed, claim) = try await RecordBindingTests().prepare(f, goal, ordinary: true)
        let task = claim.run.id
        let initial = await store.snapshot()
        let pin = try #require(initial.context.requests[task])
        try #require(pin.permitsLookupContinuation)
        let source = try #require(seed.catalog.operations.first { $0.component == "Harbor Index" })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: ContinuityConversation(fixture: f).registry, useLoop: true)
        let frames = Mutex<[ContextPurpose]>([])
        let invocations = Mutex<[String]>([])
        let status = await ListReadProbe.$observe.withValue({ id, event in
            guard id == task else { return }
            switch event {
            case .invoking: invocations.withLock { $0.append("read") }
            case .returned: invocations.withLock { $0.append("return") }
            default: break
            }
        }) {
            await ModelClient.$stubReceiver.withValue({ request in
                let frame = request.context
                let body = try frame.reviewableText()
                let lookup = Flagship.Frame.isLookup(frame.applicationInstructions)
                let index = frames.withLock { calls in
                    calls.append(lookup ? .lookup : .reply)
                    return calls.count
                }
                try #require(index <= 6)
                #expect(frame.currentMessage.sourceMessageID == claim.origin)
                #expect(frame.currentMessage.text == goal)
                #expect(frame.userUpdates == (index <= 3 ? [] : [amendment]))
                #expect(!body.contains("Studio-new") && !body.contains("Studio-old"))
                #expect(!body.contains("DISCARDED"))
                if index >= 4 {
                    #expect(!body.contains("Harbor-new"))
                    #expect(!frame.applicationInstructions.contains("Answer any pending side question first"))
                    #expect(frame.applicationInstructions.contains("Updates grant no new access."))
                }
                let result: String
                if index == 1 || index == 4 {
                    try #require(lookup)
                    let offers = frame.blocks.flatMap { $0.offers ?? [] }
                    let offered = try #require(offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
                    #expect(!body.contains("Harbor-new") && !body.contains("Harbor-old"))
                    if index == 4 && choice == .answer {
                        result = #"{"action":"answer"}"#
                    } else {
                        if index == 4 && choice == .cancel {
                            _ = try await f.service.cancelTask(task, deviceID: f.owner)
                        }
                        let input = index == 1 ? #"{"limit":1,"filter":{"title":"North"}}"# :
                            #"{"limit":1,"filter":{"title":"East"}}"#
                        result = RecordBindingTests().read(offered.handle, input, column: "note")
                    }
                } else if lookup {
                    #expect(index == 2 || (index == 5 && choice == .read))
                    result = #"{"action":"answer"}"#
                } else if index == 3 {
                    try #require(body.contains("Harbor-new") && !body.contains("Harbor-old"))
                    try await f.sendFollowUp(to: claim, mode: .steer, amendment)
                    result = "DISCARDED"
                } else {
                    #expect(body.contains("Harbor-old") == (choice == .read))
                    result = choice == .read ? "Harbor-old" : "No value checked."
                }
                return ModelOutput(text: result, inputTokens: 17, outputTokens: 3)
            }) { await runtime.run() }
        }
        let state = await store.snapshot()
        let expectedReads = choice == .read ? 2 : 1
        #expect(invocations.withLock { $0 } == Array(repeating: ["read", "return"], count: expectedReads).flatMap { $0 })
        let received = frames.withLock { $0 }
        let answer = state.app.chats.first { $0.id == f.chat.id }?.messages.first { $0.id == task }
        if choice == .cancel {
            #expect(status == .cancelled && answer == nil)
            #expect(received == [.lookup, .lookup, .reply, .lookup])
            return
        }
        try #require(status == .completed)
        let expected: [ContextPurpose] = choice == .read
            ? [.lookup, .lookup, .reply, .lookup, .lookup, .reply]
            : [.lookup, .lookup, .reply, .lookup, .reply]
        #expect(received == expected)
        #expect(answer?.text == (choice == .read ? "Harbor-old" : "No value checked."))
        let trace = try #require(state.context.traces[task])
        let sources = trace.sources.filter { $0.location.id == source.binding.id && $0.location.position.hasPrefix("operation/browse/") }
        #expect(sources.count == (choice == .read ? 1 : 0))
        #expect(trace.calls == expected.count && trace.inputTokens == 17 * expected.count)
        let ledger = state.context.calls.values.filter { $0.taskID == task }
        #expect(ledger.count == expected.count)
        #expect(ledger.allSatisfy { $0.dispatchedAt != nil && $0.receivedAt != nil &&
            $0.attemptID == claim.owner.attemptID && $0.modelID == f.model.id &&
            $0.inputTokens == 17 && $0.outputTokens == 3 })
        #expect(state.context.requests[task]?.steering.readOnly == true)
    }

    enum Timing: CaseIterable, Sendable {
        case correction, hostLookup, hostReply
    }

    /// Re-enter discovery after an invalid proposal, or after a host reply
    /// has returned to discovery. Keep the latest checkpoint in either case.
    @Test(arguments: Timing.allCases)
    func supersedeAnIntermediateDecision(_ timing: Timing) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        if timing != .correction { try await f.registerResourceHost() }
        let store = f.service.store
        let (_, claim) = try await RecordBindingTests().prepare(f, "Check North in Harbor Index.", ordinary: true)
        let task = claim.run.id
        let pin = try #require(await store.snapshot().context.requests[task])
        try #require((pin.ordinaryHostOffer != nil) == (timing != .correction))
        let amendAt = timing == .correction ? 2 : timing == .hostLookup ? 3 : 5
        let update = "Switch to East."
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: ContinuityConversation(fixture: f).registry, useLoop: true)
        let count = Mutex(0)
        let reads = Mutex(0)
        let status = await ListReadProbe.$observe.withValue({ id, event in
            if id == task, case .invoking = event { reads.withLock { $0 += 1 } }
        }) {
            await ModelClient.$stubReceiver.withValue({ request in
                let i = count.withLock { $0 += 1; return $0 }
                try #require(i <= amendAt + 3)
                let frame = request.context
                let body = try frame.reviewableText()
                let lookup = Flagship.Frame.isLookup(frame.applicationInstructions)
                #expect(frame.userUpdates == (i <= amendAt ? [] : [update]))
                if i == amendAt { try await f.sendFollowUp(to: claim, mode: .steer, update) }
                if i > amendAt {
                    #expect(!body.contains("Harbor-new") && !body.contains("Invalid filter field"))
                    #expect(!body.contains("DISCARDED"))
                    let renewed = timing != .correction && !lookup
                    #expect(frame.applicationInstructions.contains("terminal_start") == renewed)
                    #expect(!body.contains("Returned from lookup"))
                }
                let proposal: String
                if timing != .correction && i == 2 {
                    try #require(!lookup && frame.applicationInstructions.contains("continue_lookup"))
                    proposal = #"{"action":"continue_lookup"}"#
                } else if timing == .hostReply && i == 5 {
                    try #require(!lookup && body.contains("Harbor-new"))
                    proposal = "DISCARDED"
                } else if i == amendAt + 3 {
                    try #require(!lookup && body.contains("Harbor-old"))
                    proposal = "Harbor-old"
                } else if i == amendAt + 2 || (timing != .correction && (i == 1 || i == 4 && i < amendAt)) {
                    try #require(lookup)
                    proposal = #"{"action":"answer"}"#
                } else {
                    try #require(lookup)
                    let offers = frame.blocks.flatMap { $0.offers ?? [] }
                    let page = try #require(offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
                    if timing == .correction && i == 2 { #expect(body.contains("Invalid filter field")) }
                    let arguments = i == 1 ? #"{"limit":1,"filter":{"name":"North"}}"# :
                        i <= amendAt ? #"{"limit":1,"filter":{"title":"North"}}"# :
                        #"{"limit":1,"filter":{"title":"East"}}"#
                    proposal = RecordBindingTests().read(page.handle, arguments, column: "note")
                }
                return ModelOutput(text: proposal, inputTokens: 16, outputTokens: 5)
            }) { await runtime.run() }
        }
        let state = await store.snapshot()
        try #require(status == .completed)
        #expect(reads.withLock { $0 } == (timing == .hostReply ? 2 : 1))
        #expect(count.withLock { $0 } == amendAt + 3)
        #expect(state.context.traces[task]?.calls == amendAt + 3)
        #expect(state.context.traces[task]?.inputTokens == (amendAt + 3) * 16)
        #expect(state.app.chats.first?.messages.last?.text == "Harbor-old")
        #expect(state.runs.first?.hostReview == nil)
    }

    @Test func onlyAnUntouchedOfferCanStartANewHostSession() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let (_, claim) = try await RecordBindingTests().prepare(f, "Check North.", ordinary: true)
        try await f.sendFollowUp(to: claim, mode: .steer, "Use East.")
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let offer = try #require(pin.ordinaryHostOffer)
        try #require(pin.steering.readOnly && pin.mayReofferHost(in: state))
        var revoked = state
        revoked.hostToolRevision = UUID()
        #expect(!pin.mayReofferHost(in: revoked))
        var prior = pin
        prior.basis?.selectionPolicy = 3
        #expect(!prior.permitsLookupContinuation && !prior.mayReofferHost(in: state))
        prior = pin
        prior.basis?.ordinaryToolsVersion = nil
        #expect(!prior.permitsLookupContinuation && !prior.mayReofferHost(in: state))
        prior = pin
        prior.needsNewApproval = true
        #expect(!prior.permitsLookupContinuation && !prior.mayReofferHost(in: state))
        prior = pin
        prior.hostActionAttempt = claim.owner.attemptID
        #expect(!prior.mayReofferHost(in: state))
        let index = try #require(state.runs.firstIndex { $0.id == claim.run.id })
        var reviewed = state
        var record = HostActionRecord(id: UUID(), attempt: claim.owner.attemptID, call: UUID(),
            requester: pin.deviceID, executor: offer.host, sequence: 0, action: .search,
            arguments: "test", promptDigest: "test", expires: .distantFuture)
        for status in [HostActionRecord.Status.pending, .declined, .expired, .dispatching, .unknown, .returned, .failed] {
            record.status = status
            reviewed.runs[index].hostReview = record
            #expect(!pin.mayReofferHost(in: reviewed))
        }
        reviewed.runs[index].hostReview = nil
        reviewed.runs[index].hostActionHistory = [record]
        #expect(!pin.mayReofferHost(in: reviewed))
    }

    /// Pause between validating a planner result and committing the checkpoint.
    /// The later instruction must not be covered by that earlier decision.
    @Test func checkpointSealsOnlyThePlannedPrefix() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (turn, claim) = try await RecordBindingTests().prepare(f, "Check North.", ordinary: true)
        let store = f.service.store
        try await f.sendFollowUp(to: claim, mode: .steer, "Use East.")
        let planned = try #require(await store.snapshot().context.requests[claim.run.id])
        var checkpoint = TaskCheckpoint(claim: claim, step: 1)
        checkpoint.plannedSequence = planned.steering.sequence
        var choice = AgentLoop()
        choice.finish()
        checkpoint.decision = choice
        checkpoint.evidence = try turn.evidence()
        checkpoint.device = planned.deviceID
        checkpoint.accounted = 0
        try await f.sendFollowUp(to: claim, mode: .steer, "Use a different value.")
        _ = try await store.recordProgress(claim, stepID: UUID(), expectedStep: 0, phase: .ready,
                                           checkpoint: checkpoint)
        let restored = try await store.inspect { state, tx in
            try TaskLedger(tx).resumeCheckpoint(claim, in: state)
        }
        let persisted = try #require(restored)
        let live = await store.snapshot()
        let request = try #require(live.context.requests[claim.run.id])
        #expect(persisted.plannedSequence == nil)
        #expect(persisted.continuation?.goalSequence == 1)
        #expect(request.steering.sequence == 2)
        let expected = try TaskCheckpoint.Continuation(planned, in: live, book: nil)
        #expect(persisted.continuation == expected)
        #expect(throws: CheckpointError.self) {
            try TaskCheckpoint.Continuation(request, in: live, book: nil, through: 3)
        }
    }

    /// An explicit decision to stop planning remains valid after restart for
    /// the same goal. A newer accepted amendment gets its own decision.
    @Test(arguments: [false, true])
    func restartKeepsOnlyCurrentAnswerDecisions(_ amended: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (_, first) = try await RecordBindingTests().prepare(f, "Check North in Harbor Index.", ordinary: true)
        let task = first.run.id
        let registry = ContinuityConversation(fixture: f).registry
        let gateway = ModelGateway(host: f.service.host, store: f.service.store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let prep = TurnPreparation(claim: first, gateway: gateway, registry: registry, clock: .init(), useLoop: true)
        _ = try await ModelClient.$stubReceiver.withValue({ request in
            try #require(Flagship.Frame.isLookup(request.context.applicationInstructions))
            return ModelOutput(text: #"{"action":"answer"}"#, inputTokens: 11, outputTokens: 2)
        }) { try await prep.prepare(f.model, state: await f.service.store.snapshot()) }
        let update = "Check East instead."
        if amended { try await f.sendFollowUp(to: first, mode: .steer, update) }
        let reopened = try await AidesService(host: f.service.host)
        let point = try await reopened.store.inspect { state, tx in
            try TaskLedger(tx).resumeCheckpoint(first, in: state)
        }
        try #require(point?.continuation?.goalSequence == 0 && point?.decision?.finished == true)
        _ = try await reopened.resumeTask(task)
        let fresh = try #require(try await reopened.store.claimQueuedReply())
        try #require(fresh.owner != first.owner && fresh.run.id == task)
        let current = ModelGateway(host: reopened.host, store: reopened.store, chatGPT: reopened.chatGPT,
                                   localModels: reopened.localModels, client: ModelClient())
        let runtime = AgentRuntime(fresh, gateway: current, notifications: ReplyNotifications(),
                                   registry: registry, useLoop: true)
        let count = Mutex(0)
        let status = await ModelClient.$stubReceiver.withValue({ request in
            let i = count.withLock { $0 += 1; return $0 }
            try #require(i <= (amended ? 2 : 1))
            let frame = request.context
            #expect(frame.userUpdates == (amended ? [update] : []))
            let lookup = Flagship.Frame.isLookup(frame.applicationInstructions)
            #expect(lookup == (amended && i == 1))
            let answer = lookup ? #"{"action":"answer"}"# : "Reply after restart."
            return ModelOutput(text: answer, inputTokens: 14, outputTokens: 4)
        }) { await runtime.run() }
        try #require(status == .completed)
        let state = await reopened.store.snapshot()
        let calls = state.context.calls.values.filter { $0.taskID == task }
        #expect(calls.filter { $0.attemptID == first.owner.attemptID }.count == 1)
        #expect(calls.filter { $0.attemptID == fresh.owner.attemptID }.count == (amended ? 2 : 1))
        #expect(calls.allSatisfy { $0.modelID == f.model.id && $0.receivedAt != nil })
        #expect(state.app.metrics.requests == calls.count)
    }
}
#endif
