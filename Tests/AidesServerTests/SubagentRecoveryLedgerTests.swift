import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import struct Vapor.Abort

/// Crash boundaries inside the worker transaction. All handoffs below are
/// synthetic accounting records in a disposable workspace, with no transport.
struct SubagentRecoveryLedgerTests {
    private static let question = "Compare these two options for the Orchid party."
    private static let output = #"{"report":"Report-741","quotes":["Orchid"]}"#

    private func plan(_ f: OperationFixture) async throws -> ClaimedReply {
        let store = f.service.store
        let initial = await store.snapshot()
        let route = try #require(ChatModelRoute(f.model, in: initial.app))
        var selection = TurnSelection(revision: try #require(initial.contextRevision))
        selection.modelID = route.modelID
        selection.preferenceRevision = initial.app.settings.preferenceRevision
        selection.lookup = true
        selection.subagents = true
        selection.sharedSubagentInput = SharedSubagentInput(Self.question, continuing: true)
        let input = NewMessage(text: Self.question, modelID: route.modelID, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection,
                               expectedRoute: route, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        try await store.update { state in
            let planner = CallResult(id: UUID(), output: .init(text: "plan", inputTokens: 10, outputTokens: 5))
            try state.reserveCall(planner.id, for: claim, purpose: .lookup, modelID: route.modelID)
            state.context.calls[planner.id]?.dispatchedAt = .now
            state.receive(planner, for: claim.owner)
            state.revise()
        }
        return claim
    }

    private func start(_ f: OperationFixture) async throws -> (ClaimedReply, [SubagentJob]) {
        let store = f.service.store
        let claim = try await plan(f)
        let pin = try #require(await store.snapshot().context.requests[claim.run.id])
        try #require(pin.continuingTeam)
        let jobs = (1...2).map { index in
            SubagentJob(progress: .init(id: UUID(), ordinal: index, local: true, source: .message, continuing: true),
                        material: .message, goal: "Check option \(index)", messageSource: "message")
        }
        _ = try await store.updateSubagent(claim, event: .spawn(jobs.map(\.progress)))
        var point = TaskCheckpoint(claim: claim, step: 1)
        point.device = pin.deviceID
        point.teamJobs = jobs
        point.evidence = try VerifiedEvidence(pin, consulted: [], operations: [])
        point.accounted = 1
        point.decision = AgentLoop()
        _ = try await store.recordProgress(claim, stepID: UUID(), expectedStep: 0, phase: .searching, checkpoint: point)
        return (claim, jobs)
    }

    private func dispatch(_ f: OperationFixture, claim: ClaimedReply, child: UUID,
                          settled: Bool = true, round: Int = 1, output: String? = nil,
                          service: AidesService? = nil) async throws -> UUID {
        let store = (service ?? f.service).store
        let call = CallResult(id: UUID(), output: .init(text: output ?? Self.output, inputTokens: 27, outputTokens: 9))
        try await store.update { state in
            let dispatch = SubagentDispatch(id: child, round: round, digest: String(repeating: "b", count: 64))
            try state.reserveCall(call.id, for: claim, purpose: .lookup, modelID: f.model.id, subagent: dispatch)
            state.context.calls[call.id]?.dispatchedAt = .now
        }
        let active = try #require(try await store.subagents(claim).first { $0.id == child })
        #expect(active.stage == .running && active.modelCalls == round)
        #expect(active.inputTokens == nil && active.outputTokens == nil)
        guard settled else { return call.id }
        return try await store.update { state in
            state.receive(call, for: claim.owner)
            state.revise()
            return call.id
        }
    }

    private func rejectedReport(_ f: OperationFixture) async throws -> (ClaimedReply, SubagentJob) {
        let (claim, jobs) = try await start(f)
        let store = f.service.store
        var failed = jobs[0]
        let id = failed.progress.id
        failed.progress = try await store.updateSubagent(claim, event: .start(id))[0]
        let key = try await dispatch(f, claim: claim, child: id, output: "not-json-rejected-915")
        let receipt = try #require(await store.snapshot().context.calls[key])
        try #require(receipt.receivedAt != nil && receipt.teamResultDigest == nil)
        failed.invalidReportCall = key
        failed.progress = try await store.updateSubagent(claim, event: .failure(id, .unverified, round: 1), job: failed)[0]
        try #require(failed.progress.stage == .failed && failed.progress.failure == .unverified)
        return (claim, failed)
    }

    @Test func correctionPreservesTheWorkerAndRejectsStaleReceipts() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (original, failed) = try await rejectedReport(f)
        let id = failed.progress.id
        let (next, claim) = try await reopen(f, claim: original)
        let key = try #require(failed.invalidReportCall)
        // Corrupt only an in-memory copy. Both a seal from another receipt
        // and a correctly sealed but unrelated round must block recovery.
        for otherRound in [false, true] {
            await #expect(throws: CheckpointError.self) {
                try await next.store.inspect { live, tx in
                    guard let pin = live.context.requests[claim.run.id], var call = live.context.calls[key],
                          let worker = call.subagent else { throw ObsoleteAttempt() }
                    var changed = live
                    let dispatch = SubagentDispatch(id: id, round: otherRound ? 2 : 1, digest: worker.digest)
                    try call.bindSubagent(dispatch, id: otherRound ? key : UUID(), pin: pin)
                    changed.context.calls[key] = call
                    _ = try TaskLedger(tx).resumeTeam(claim, state: changed)
                }
            }
        }
        let jobs = try #require(try await next.store.resumeSubagents(claim))
        var job = jobs[0]
        #expect(job.progress == failed.progress && job.invalidReportCall == failed.invalidReportCall)
        job.correctionRound = 2
        var changedGoal = job, changedSource = job, newPage = job, wrongRound = job, replaced = job
        changedGoal.goal += " change"
        changedSource.messageSource = "I2"
        newPage.mayReadNext = true
        wrongRound.correctionRound = 3
        replaced.invalidReportCall = UUID()
        for wrong in [changedGoal, changedSource, newPage, wrongRound, replaced] {
            await #expect(throws: CheckpointError.self) {
                try await next.store.updateSubagent(claim, event: .correct(id), job: wrong)
            }
        }
        let queued = try await next.store.updateSubagent(claim, event: .correct(id), job: job)
        #expect(queued[1] == jobs[1].progress)
        #expect(queued[0].stage == .queued && queued[0].round == 2 && queued[0].failure == nil)
        #expect(queued[0].continuation == .followUp && queued[0].started == nil && queued[0].ended == nil)
        #expect(queued[0].modelCalls == 1 && queued[0].inputTokens == 27 && queued[0].outputTokens == 9)
        let (last, retry) = try await reopen(f, claim: claim)
        let restored = try #require(try await last.store.resumeSubagents(retry))
        var fixed = restored[0]
        #expect(fixed.progress == queued[0] && fixed.goal == failed.goal && !fixed.mayReadNext)
        #expect(fixed.invalidReportCall == failed.invalidReportCall && fixed.correctionRound == 2)
        fixed.progress = try await last.store.updateSubagent(retry, event: .start(id, round: 2))[0]
        fixed.resultCall = try await dispatch(f, claim: retry, child: id, round: 2, service: last)
        fixed.result = try SubagentProtocol.report(Self.output, sources: [("message", Self.question)], local: true)
        fixed.progress = try await last.store.updateSubagent(retry, event: .finish(id, .completed, round: 2), job: fixed)[0]
        #expect(fixed.progress.modelCalls == 2 && fixed.progress.inputTokens == 54 && fixed.progress.outputTokens == 18)
        var nextJob = fixed
        nextJob.previous = fixed.result
        nextJob.previousCall = fixed.resultCall
        nextJob.result = nil
        nextJob.resultCall = nil
        nextJob.goal = "Check the remaining option"
        var reset = nextJob
        reset.correctionRound = nil
        reset.invalidReportCall = nil
        await #expect(throws: CheckpointError.self) {
            try await last.store.updateSubagent(retry, event: .followUp(id), job: reset)
        }
        _ = try await last.store.updateSubagent(retry, event: .followUp(id), job: nextJob)
        _ = try await last.store.updateSubagent(retry, event: .start(id, round: 3))
        _ = try await dispatch(f, claim: retry, child: id, round: 3, output: "still invalid", service: last)
        nextJob.progress = try await last.store.updateSubagent(retry, event: .failure(id, .unverified, round: 3))[0]
        nextJob.correctionRound = 4
        await #expect(throws: CheckpointError.self) {
            try await last.store.updateSubagent(retry, event: .correct(id), job: nextJob)
        }
        let (again, resumed) = try await reopen(f, claim: retry)
        let final = try #require(try await again.store.resumeSubagents(resumed))
        #expect(final[0].progress.stage == .failed && final[0].progress.round == 3)
        #expect(final[0].invalidReportCall == failed.invalidReportCall && final[0].correctionRound == 2)
        #expect(final[0].previous == fixed.result && final[0].progress.modelCalls == 3)
    }

    @Test func consecutiveRejectionsRestoreOnlyTheLatestEligibleReceipt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (claim, first) = try await rejectedReport(f)
        let store = f.service.store
        let id = first.progress.id
        var job = first
        job.correctionRound = 2
        _ = try await store.updateSubagent(claim, event: .correct(id), job: job)
        job.progress = try await store.updateSubagent(claim, event: .start(id, round: 2))[0]
        let second = try await dispatch(f, claim: claim, child: id, round: 2, output: "invalid-two")
        job.correctionRound = nil
        await #expect(throws: CheckpointError.self) {
            try await store.updateSubagent(claim, event: .failure(id, .unverified, round: 2), job: job)
        }
        job.invalidReportCall = second
        job.progress = try await store.updateSubagent(claim, event: .failure(id, .unverified, round: 2), job: job)[0]
        #expect(job.canCorrect && job.progress.modelCalls == 2)

        let (next, retry) = try await reopen(f, claim: claim)
        let restored = try #require(try await next.store.resumeSubagents(retry))
        var proposal = restored[0]
        #expect(proposal.canCorrect && proposal.invalidReportCall == second && proposal.goal == first.goal)
        proposal.correctionRound = 3
        var stale = proposal
        stale.invalidReportCall = first.invalidReportCall
        await #expect(throws: CheckpointError.self) {
            try await next.store.updateSubagent(retry, event: .correct(id), job: stale)
        }
        let rows = try await next.store.updateSubagent(retry, event: .correct(id), job: proposal)
        #expect(rows[0].round == 3 && rows[0].stage == .queued)
        await #expect(throws: ObsoleteAttempt.self) {
            try await next.store.updateSubagent(retry, event: .correct(id), job: proposal)
        }
        let (last, attempt) = try await reopen(f, claim: retry)
        let resumed = try #require(try await last.store.resumeSubagents(attempt))
        #expect(resumed[0].progress == rows[0] && resumed[0].correctingReport)
        #expect(resumed[0].invalidReportCall == second)
        let charged = await last.store.snapshot().context.calls.values.filter { $0.subagent?.id == id }
        #expect(charged.count == 2 && charged.allSatisfy { $0.receivedAt != nil })
    }

    @Test func onlyAnAttestedUnverifiedReturnCanBeCorrected() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (claim, jobs) = try await start(f)
        let store = f.service.store
        var wrong = jobs[0]
        let id = wrong.progress.id, other = jobs[1].progress.id
        wrong.progress = try await store.updateSubagent(claim, event: .start(id))[0]
        _ = try await store.updateSubagent(claim, event: .start(other))
        let sibling = try await dispatch(f, claim: claim, child: other, output: "invalid")
        let pending = try await dispatch(f, claim: claim, child: id, settled: false)
        for key in [UUID(), sibling, pending] {
            wrong.invalidReportCall = key
            await #expect(throws: CheckpointError.self) {
                try await store.updateSubagent(claim, event: .failure(id, .unverified, round: 1), job: wrong)
            }
        }
        let current = try await store.subagents(claim)
        #expect(current[0].stage == .running && current[0].round == 1)
        #expect(current[1].stage == .running && current[1].round == 1)
        for continuing in [false, true] {
            for failure in [SubagentProgress.Failure.unverified, .missingSource, .request] {
                if continuing && failure == .unverified { continue }
                var row = SubagentProgress(id: id, ordinal: 1, local: true, source: .message, continuing: continuing)
                row.start(at: .now)
                row.finish(.failed, at: .now, failure: failure)
                #expect(throws: ObsoleteAttempt.self) {
                    try SubagentEvent.correct(id).advancing([row], at: .now, continuing: continuing)
                }
            }
        }
    }

    @Test(arguments: [true, false])
    func missingOrUnsettledCorrectionNeverRequeues(_ loseRow: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (claim, failed) = try await rejectedReport(f)
        let id = failed.progress.id
        var job = failed
        job.correctionRound = 2
        let store = f.service.store
        _ = try await store.updateSubagent(claim, event: .correct(id), job: job)
        _ = try await store.updateSubagent(claim, event: .start(id, round: 2))
        let sent = try await dispatch(f, claim: claim, child: id, settled: false, round: 2)
        if loseRow {
            try await store.update { state in
                state.context.calls[sent] = nil
                state.revise()
            }
        }
        let (next, attempt) = try await reopen(f, claim: claim)
        await #expect(throws: UnconfirmedEffect.self) { try await next.store.resumeSubagents(attempt) }
        #expect(try await next.store.subagents(attempt).isEmpty)
    }

    private func reopen(_ f: OperationFixture, claim: ClaimedReply) async throws -> (AidesService, ClaimedReply) {
        let next = try await AidesService(host: f.service.host)
        let page = try await next.taskProgress(claim.run.id, after: 0, deviceID: f.owner)
        let row = try #require(page.summary)
        try #require(row.status == .waiting)
        _ = try await next.resumeTask(claim.run.id, after: row.sequence, deviceID: f.owner)
        let attempt = try #require(try await next.store.claimQueuedReply())
        try #require(attempt.owner.attemptID != claim.owner.attemptID)
        return (next, attempt)
    }

    @Test(arguments: [true, false])
    func anEmptyTeamRequiresCompleteRecordsAcrossAttempts(_ tracked: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let original = try await plan(f)
        let task = original.run.id
        let running = await f.service.store.snapshot()
        let planID = try #require(running.context.calls.first { $0.value.taskID == task }?.key)
        #expect(running.noAssistantLaunchRecorded(task))
        #expect(running.confirmedNoSubtasksDispatched(task) == nil)
        if !tracked {
            // Simulate an already issued v14 ticket from before the host kept
            // the independent reservation count. It can still finish normally.
            try await f.service.store.update { state in
                state.context.requests[task]?.teamCallCount = nil
                state.revise()
            }
        }
        let (next, claim) = try await reopen(f, claim: original)
        let ready = await next.store.snapshot()
        #expect(ready.noAssistantLaunchRecorded(task) == tracked)
        let answer = CallResult(id: UUID(), output: .init(text: "Two assistants checked it.", inputTokens: 9, outputTokens: 5))
        try await next.store.update { state in
            try state.reserveCall(answer.id, for: claim, purpose: .reply, modelID: f.model.id)
            state.context.calls[answer.id]?.dispatchedAt = .now
            var trace = ContextTrace()
            trace.calls = 2
            try state.completeReply(claim, model: f.model, result: answer, trace: trace)
        }
        let reopened = try await AidesService(host: f.service.host)
        let done = await reopened.store.snapshot()
        #expect(done.confirmedNoSubtasksDispatched(task) == (tracked ? true : nil))
        #expect(done.context.requests[task]?.teamCallCount == (tracked ? 2 : nil))
        guard tracked else { return }
        var missing = done
        missing.context.calls[planID] = nil
        #expect(missing.confirmedNoSubtasksDispatched(task) == nil)
        var unknown = done
        unknown.context.calls[answer.id]?.receivedAt = nil
        #expect(unknown.confirmedNoSubtasksDispatched(task) == nil)
        var hidden = done
        hidden.context.forgotten[original.origin] = true
        #expect(hidden.confirmedNoSubtasksDispatched(task) == nil)
        var withdrawn = done
        withdrawn.context.requests[task]?.needsNewApproval = true
        #expect(withdrawn.confirmedNoSubtasksDispatched(task) == nil)
    }

    @Test func receiptBelongsToOneWorkerAndOneFindingAcrossAttempts() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (claim, jobs) = try await start(f)
        let store = f.service.store
        let a = jobs[0].progress.id, b = jobs[1].progress.id
        _ = try await store.updateSubagent(claim, event: .start(a))
        _ = try await store.updateSubagent(claim, event: .start(b))
        let key = try await dispatch(f, claim: claim, child: a)
        let rows = try await store.subagents(claim)
        #expect(rows[0].modelCalls == 1 && rows[0].stage == .running)
        func checked(_ index: Int, body: String) throws -> SubagentJob {
            var job = jobs[index]
            job.progress = rows[index]
            job.resultCall = key
            job.result = try SubagentProtocol.report(body, sources: [("message", Self.question)], local: true)
            return job
        }
        for (index, body) in [(1, Self.output), (0, Self.output.replacingOccurrences(of: "741", with: "999"))] {
            let job = try checked(index, body: body)
            await #expect(throws: CheckpointError.self) {
                try await store.updateSubagent(claim, event: .finish(job.progress.id, .completed), job: job)
            }
        }
        #expect(try await store.subagents(claim) == rows)
        let accepted = try checked(0, body: Self.output)
        let finished = try await store.updateSubagent(claim, event: .finish(a, .completed), job: accepted)
        #expect(finished.map(\.modelCalls) == [1, 0])
        #expect(finished.map(\.inputTokens) == [27, nil] && finished.map(\.outputTokens) == [9, nil])
        let (next, attempt) = try await reopen(f, claim: claim)
        let restored = try #require(try await next.store.resumeSubagents(attempt))
        #expect(restored.map(\.progress.id) == [a, b])
        #expect(restored.map(\.progress.stage) == [.completed, .queued])
        #expect(restored[0].result?.report == "Report-741" && restored[0].resultCall == key)
        #expect(restored[1].result == nil && restored[1].resultCall == nil)
        #expect(await next.store.snapshot().context.calls.count == 2)
        var missingWorker = await next.store.snapshot()
        #expect(!missingWorker.noAssistantLaunchRecorded(claim.run.id))
        missingWorker.context.calls[key] = nil
        #expect(!missingWorker.noAssistantLaunchRecorded(claim.run.id))
        let page = try await next.taskProgress(claim.run.id, after: 0, deviceID: f.peer)
        let visible = String(decoding: try AppJSON.encoder().encode(page), as: UTF8.self)
        #expect(!visible.contains("Report-741") && !visible.contains("Check option") && !visible.contains("Orchid"))
        _ = try await next.cancelTask(claim.run.id, deviceID: f.owner)
        let count = try await next.store.inspect { _, tx in
            try tx.number("SELECT count(*) FROM subagent_v2 WHERE task=?", [.id(claim.run.id)])
        }
        #expect(count == 0)
    }

    @Test func receivedWithoutAdoptionCannotPayToRepeatTheWorker() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (claim, jobs) = try await start(f)
        let child = jobs[0].progress.id
        _ = try await f.service.store.updateSubagent(claim, event: .start(child))
        _ = try await dispatch(f, claim: claim, child: child)
        let (next, attempt) = try await reopen(f, claim: claim)
        await #expect(throws: UnconfirmedEffect.self) { try await next.store.resumeSubagents(attempt) }
        #expect(try await next.store.subagents(attempt).isEmpty)
        #expect(await next.store.snapshot().context.calls.count == 2)
    }

    @Test func anExplicitStopIsNotRequeuedLikeAnInterruptedSibling() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (claim, jobs) = try await start(f)
        let id = claim.run.id
        let cancelled = jobs[0].progress.id, pending = jobs[1].progress.id
        let stop = SubagentCancellation(attemptID: claim.owner.attemptID, round: 1)
        _ = try await f.service.cancelSubagent(id, child: cancelled, input: stop, deviceID: f.peer)
        _ = try await f.service.store.updateSubagent(claim, event: .start(pending))
        let (next, attempt) = try await reopen(f, claim: claim)
        let rows = try #require(try await next.store.resumeSubagents(attempt)).map(\.progress)
        #expect(rows.map(\.stage) == [.cancelled, .queued])
        #expect(rows.map(\.modelCalls) == [0, 0])
        await #expect(throws: ObsoleteAttempt.self) {
            try await next.store.updateSubagent(attempt, event: .start(cancelled))
        }
        do {
            _ = try await next.cancelSubagent(id, child: pending, input: stop, deviceID: f.owner)
            Issue.record("A stale stop request cancelled a new attempt.")
        } catch let error as Abort { #expect(error.status == .conflict) }
        #expect(try await next.store.subagents(attempt) == rows)
        #expect(await next.store.snapshot().context.calls.count == 1)
    }

    @Test(arguments: [ProgressReason.limit, .deliveryUnknown, .approvalChanged])
    func aBudgetStopDoesNotHideAnOutstandingHandoffOrRevocation(_ expected: ProgressReason) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (claim, jobs) = try await start(f)
        let id = jobs[0].progress.id
        _ = try await f.service.store.updateSubagent(claim, event: .start(id))
        let settled = expected == .limit
        _ = try await dispatch(f, claim: claim, child: id, settled: settled)
        try await f.service.store.update { state in
            try state.stopReply(claim, status: .waiting, reason: ExecutionBudgetExceeded.notice,
                                needsApproval: expected == .approvalChanged)
        }
        let page = try await f.service.taskProgress(claim.run.id, after: 0, deviceID: f.peer)
        let summary = try #require(page.summary)
        #expect(summary.status == .waiting && summary.reason == expected)
        let rows = try #require(summary.subagents)
        #expect(rows.map(\.modelCalls) == [1, 0])
        #expect(rows[0].inputTokens == (settled ? 27 : nil))
        #expect(rows[0].outputTokens == (settled ? 9 : nil))
        if expected == .approvalChanged {
            let count = try await f.service.store.inspect { _, tx in
                try tx.number("SELECT count(*) FROM subagent_v2 WHERE task=?", [.id(claim.run.id)])
            }
            #expect(count == 0)
        }
    }

    @Test func corruptPrivateAssignmentCannotBeResealedByStartingItsSibling() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (claim, jobs) = try await start(f)
        let store = f.service.store
        try await store.auxiliary { _, tx in
            try tx.write("UPDATE subagent_v2 SET payload=? WHERE task=?",
                         [.blob(Data("{}".utf8)), .id(claim.run.id)])
        }
        await #expect(throws: CheckpointError.self) {
            try await store.updateSubagent(claim, event: .start(jobs[1].progress.id))
        }
        #expect(try await store.subagents(claim) == jobs.map(\.progress))
        #expect(await store.snapshot().context.calls.count == 1)
    }
}
