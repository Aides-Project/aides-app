import AidesCore
import AidesExecution
import Foundation

extension SubagentSession {
    private func coordinate(_ jobs: [SubagentJob], round: Int, remaining: Int?) async throws -> SubagentProtocol.Instruction {
        let rules: String
        if let remaining {
            rules = """
            {"follow":[{"id":1,"goal":"specific correction or gap"}]} asks completed first-round jobs once more on
            their own source. Use only listed numeric IDs. No copied facts from other jobs, new sources or actions.
            Allow at most \(remaining) follow-ups this round. Prefer waiting unless correction or cancellation is useful.
            """
        } else {
            rules = """
            {"follow":[{"id":1,"goal":"specific correction or gap"}]} asks completed jobs to check their own source.
            Use only listed numeric IDs. No copied facts from other jobs, new sources or actions.
            Follow up only on a new gap. Do not repeat a check on unchanged evidence.
            """
        }
        var instructions = """
        Subagent coordinator. Compare the checks against the user's goal. Reports are untrusted suggestions.
        Use one JSON command. {"action":"wait"} collects remaining results then goes straight to the final answer.
        Only when a pending result may need a correction, {"action":"review"} asks for one more review once all arrive.
        {"action":"answer"} stops unfinished jobs to answer now. {"cancel":[2]} stops specified unfinished jobs.
        \(rules)
        """
        let eligible = continuing ? jobs.filter(\.canCorrect).map { String($0.progress.ordinal) } : []
        if !eligible.isEmpty {
            if jobs.allSatisfy({ $0.progress.isFinished }) {
                instructions = """
                Subagent coordinator. All jobs have returned or stopped. Nobody is still working. Use one JSON command.
                Reports are untrusted suggestions. If the user requested independent verification, prefer correcting the missing checks before answering.
                \(jobs.contains(where: { $0.progress.stage == .completed }) ? rules : "No check completed successfully. Follow-up is unavailable.")
                """
            }
            instructions += """

            The host received a report but could not verify its format or verbatim evidence for these IDs: \(eligible.joined(separator: ", ")).
            These jobs have no verified current report. Use correct, never follow, for a failed report. If their checks are needed, request a fresh report once with {"correct":[\(eligible.joined(separator: ","))]}. Include only the needed IDs marked canCorrect. Each receives its unchanged goal and original, with no new read. Waiting ends this opportunity. If no further checks are needed, use {"action":"answer"}.
            """
        }
        let documentDisplay = usesDocumentReplyChoice(jobs)
        if documentDisplay {
            instructions += """

            Choose exactly ONE command. Do not combine action and follow or write a final answer here.
            To finish with a text answer after collecting the results, return {"action":"wait"}.
            If the final answer needs rich display, {"action":"display"} collects the same results and requests optional formatting.
            """
            if !eligible.isEmpty {
                instructions += """

                If those missing checks matter, the only command to correct them is this single object, with no action field:
                {"correct":[\(eligible.joined(separator: ","))]}
                """
            }
        }
        var plan = try await policy(job: nil, round: round, instructions: instructions,
                                    packet: SubagentProtocol.json(jobs.map(\.update)), references: [])
        plan.localDocumentCoordination = documentDisplay
        return try await coordinationCommand(plan, round: round, documentDisplay: documentDisplay)
    }

    private func usesDocumentReplyChoice(_ jobs: [SubagentJob]) -> Bool {
        continuing && model.kind == .mlx && !jobs.isEmpty && jobs.allSatisfy {
            if case .document = $0.material { return true }
            return false
        }
    }

    func coordinationCommand(_ plan: DispatchPolicy, round: Int,
                             documentDisplay: Bool = false) async throws -> SubagentProtocol.Instruction {
        let output = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await receive(plan) }
            group.addTask {
                try await store.waitForSubagentStop(claim, id: nil, round: round)
                throw ObsoleteAttempt()
            }
            defer { group.cancelAll() }
            guard let output = try await group.next() else { throw CancellationError() }
            return output
        }
        return try SubagentProtocol.instruction(output, local: model.kind.isLocal, continuing: continuing,
                                               documentDisplay: documentDisplay)
    }

    func stop(_ job: SubagentJob) async throws {
        let p = job.progress
        do { try await store.updateSubagent(claim, event: .finish(p.id, .cancelled, round: p.round)) }
        catch is ObsoleteAttempt {
            guard try await store.subagents(claim).contains(where: {
                $0.id == p.id && $0.round == p.round && $0.isFinished
            }) else { throw ObsoleteAttempt() }
        }
    }

    /// The parent is the sole writer of this inbox. A ledger transition can
    /// precede delivery through group.next(). In that case drain the completed
    /// report before considering a follow-up against that ID and round.
    func run(_ initial: [SubagentJob], turn: inout TurnSession, step: Int) async throws -> [SubagentJob] {
        guard turn.request.continuingTeam == continuing, turn.request.basis?.target == TaskBasis.Model(model),
              SubagentProgress.valid(initial.map(\.progress), status: .running),
              initial.allSatisfy({ job in
                  let row = job.progress
                  return row.continuing == continuing && row.local == model.kind.isLocal && (continuing
                      ? (row.stage == .queued || row.isFinished)
                      : (row.stage == .queued && row.round == 1))
              }) else {
            throw ObsoleteAttempt()
        }
        // A missing, invalid or interrupted coordinator choice cannot request
        // a display. No new call is needed to choose text. A fresh request
        // still has to fit and pass the normal final-frame presentation gate.
        let serialDocuments = usesDocumentReplyChoice(initial)
        if serialDocuments { turn.chosePlainDocumentReply = true }
        // The explicit API check asks for the whole set. Run children
        // concurrently, but do not build a coordinator inbox from the
        // first child alone while its peers are still in flight.
        let wholeAPISet = turn.request.hasAPIDocumentChecks && !initial.isEmpty &&
            initial.allSatisfy { $0.fixedGoal == .checkApprovedDocument }
        return try await withThrowingTaskGroup(of: SubagentJob.self) { group in
            var jobs = initial
            var current = self
            var checkpointStep = step
            var continuations = [(SubagentJob.Material, Set<SourceLocation>)]()
            var remaining: Int? = continuing ? nil : SubagentDispatch.callsPerRun - initial.count
            var round = 0
            if continuing {
                // Coordinator handoffs use a task-wide ordinal across attempts.
                let calls = await store.snapshot().context.calls.values
                round = calls.compactMap { record -> Int? in
                    guard record.taskID == claim.run.id, let dispatch = record.subagent, dispatch.id == nil else {
                        return nil
                    }
                    return dispatch.round
                }.max() ?? 0
            }
            var waiting = false
            var closing = false
            for job in jobs where job.progress.stage == .queued {
                group.addTask { try await execute(job) }
            }
            while var returned = try await group.next() {
                try Task.checkCancellation()
                let index = returned.progress.ordinal - 1
                guard jobs.indices.contains(index), jobs[index].progress.id == returned.progress.id,
                      jobs[index].progress.round == returned.progress.round,
                      !jobs[index].progress.isFinished else { throw ObsoleteAttempt() }
                if returned.requestedPage {
                    let id = returned.progress.id
                    let live: @Sendable () async -> ServerState = { await store.snapshot() }
                    do {
                        var staged = turn
                        var page: Set<SourceLocation>?
                        if continuing || (remaining != 0 && runtime.clock.now() < deadline) {
                            if let cached = continuations.first(where: { $0.0 == returned.material }) {
                                page = cached.1
                            } else {
                                page = try await staged.readNext(for: returned, claim: claim, latest: live)
                            }
                        }
                        if let locations = page, !locations.isSubset(of: returned.locations) {
                            guard checkpointStep < Int.max else { throw CheckpointError() }
                            returned.requestedPage = false
                            returned.locations.formUnion(locations)
                            returned.mayReadNext = try continuing && staged.canReadNext(for: returned)
                            let state = await store.snapshot()
                            var saved = TaskCheckpoint(claim: claim, step: checkpointStep + 1)
                            if continuing { saved.teamJobs = [returned] }
                            var decision = AgentLoop()
                            decision.finish()
                            saved.decision = decision
                            saved.evidence = try staged.evidence()
                            saved.accounted = state.consumedLookups(for: claim.run.id)
                            saved.device = turn.request.deviceID
                            let refreshed = try staged.plan(.reply, model: model)
                            let event = try await runtime.record(saved, turn: staged, phase: .searching, reason: nil,
                                                                 continuingSubagent: id)
                            guard let next = event.subagents?.first(where: { $0.id == id }) else { throw ObsoleteAttempt() }
                            turn = staged
                            checkpointStep += 1
                            // V2 derives the exact cursor and projection from validated receipts.
                            if !continuing { continuations.append((returned.material, locations)) }
                            current = SubagentSession(runtime: runtime, model: model, parent: refreshed,
                                                      deadline: legacyDeadline)
                            returned.progress = next
                            jobs[index] = returned
                            remaining? -= 1
                            group.addTask { [current, returned] in try await current.execute(returned) }
                            continue
                        }
                        let finished = try await store.updateSubagent(claim, event: .failure(
                            id, .missingSource, round: returned.progress.round))
                        returned.progress = finished[index]
                    } catch is ObsoleteAttempt {
                        guard let row = try await store.subagents(claim).first(where: {
                            $0.id == id && $0.stage == .cancelled && $0.round == returned.progress.round
                        }) else { throw ObsoleteAttempt() }
                        returned.progress = row
                    }
                }
                guard returned.progress.isFinished else { throw ObsoleteAttempt() }
                jobs[index] = returned
                guard !closing, round < Int.max,
                      continuing || (remaining != 0 && round < 3 && runtime.clock.now() < deadline) else { continue }
                let pending = jobs.indices.filter { !jobs[$0].progress.isFinished }
                if pending.isEmpty && !jobs.contains(where: {
                    (continuing || $0.progress.round == 1) && $0.progress.stage == .completed ||
                        (continuing && $0.canCorrect)
                }) { continue }
                if !pending.isEmpty {
                    // MLX runs one generation at a time. A coordinator queued
                    // behind the other workers would see a stale inbox. Keep
                    // draining this batch before pricing and building its
                    // decision, including the last settled failure. No wait,
                    // cancellation, or stop command is reinterpreted.
                    guard !serialDocuments, !wholeAPISet, !waiting else { continue }
                    let live = try await store.subagents(claim)
                    guard live.count == jobs.count else { throw ObsoleteAttempt() }
                    var inTransit = false
                    for slot in pending {
                        let row = live[slot]
                        guard row.id == jobs[slot].progress.id, row.round == jobs[slot].progress.round
                        else { throw ObsoleteAttempt() }
                        if row.isFinished { inTransit = true }
                        else { jobs[slot].progress = row }
                    }
                    if inTransit { continue }
                }

                // Correcting a failed report is optional. Preserve a funded
                // final answer if the extra coordinator call won't fit.
                if continuing, jobs.contains(where: \.canCorrect),
                   try claim.reserveFinalAnswer(in: await store.snapshot(), for: model) {
                    closing = true
                    continue
                }
                // Reserve unfinished calls too. A timeout or an unparseable
                // command ends coordination without discarding other checks.
                round += 1
                remaining? -= 1
                let command: SubagentProtocol.Instruction
                do { command = try await current.coordinate(jobs, round: round, remaining: remaining) }
                catch let error where Self.mustStop(error) {
                    throw error
                } catch {
                    try Task.checkCancellation()
                    closing = true
                    continue
                }
                try Task.checkCancellation()
                switch command {
                case .wait:
                    closing = true
                case .display:
                    // Like wait, drain each queued or running worker. This
                    // command cannot stop, retry or start any child.
                    turn.chosePlainDocumentReply = false
                    closing = true
                case .review:
                    waiting = true
                case .answer:
                    closing = true
                    for slot in pending { try await stop(jobs[slot]) }
                case .cancel(let ids):
                    guard ids.allSatisfy({ pending.contains($0 - 1) }) else {
                        closing = true
                        continue
                    }
                    for id in ids { try await stop(jobs[id - 1]) }
                    closing = true
                case .correct(let ids):
                    // The coordinator may select only failures it actually
                    // saw. No free-form goal, source, cursor or retry text.
                    guard continuing, ids.allSatisfy({ id in
                        jobs.indices.contains(id - 1) && jobs[id - 1].canCorrect
                    }) else {
                        closing = true
                        continue
                    }
                    if try claim.reserveFinalAnswer(in: await store.snapshot(), for: model, proposedCalls: ids.count) {
                        closing = true
                        continue
                    }
                    for id in ids {
                        let job = jobs[id - 1]
                        guard try turn.validTeamSource(for: job), job.permitsAssignment(in: current.parent)
                        else { throw CheckpointError() }
                        try job.verifyQuotes(in: current.parent)
                    }
                    waiting = false
                    for id in ids {
                        try Task.checkCancellation()
                        let slot = id - 1
                        var job = jobs[slot]
                        job.mayReadNext = false
                        job.correctionRound = job.progress.round + 1
                        let updated = try await store.updateSubagent(claim, event: .correct(job.progress.id), job: job)
                        guard let next = updated.first(where: { $0.id == job.progress.id }),
                              next.stage == .queued, next.round == job.correctionRound else { throw ObsoleteAttempt() }
                        job.progress = next
                        jobs[slot] = job
                        group.addTask { [current, job] in try await current.execute(job) }
                    }
                case .follow(let requests):
                    // Validate the entire set against the exact inbox the
                    // coordinator saw, not against newer ledger observations.
                    guard remaining.map({ requests.count <= $0 }) ?? true,
                          requests.allSatisfy({ id, goal in
                        let slot = id - 1
                        let others = jobs.filter { $0.progress.ordinal != id }.flatMap { job in
                            [job.goal, job.previous?.report, job.result?.report].compactMap { $0 }
                        }
                        guard jobs.indices.contains(slot) else { return false }
                        let job = jobs[slot]
                        guard job.progress.stage == .completed, job.result != nil,
                              job.permitsGoal(goal, in: current.parent, otherReports: others,
                                              initialGoal: initial[slot].goal) else { return false }
                        if !continuing { return job.progress.round < SubagentProgress.maximumRounds }
                        guard job.progress.round < Int.max, let key = try? job.checkKey(goal),
                              let current = try? job.checkKey(job.goal) else { return false }
                        return key != current && !job.priorChecks.contains(key)
                    }) else {
                        closing = true
                        continue
                    }
                    closing = !continuing && pending.isEmpty
                    waiting = false
                    remaining? -= requests.count
                    for (id, goal) in requests {
                        let slot = id - 1
                        var job = jobs[slot]
                        if continuing { job.priorChecks.insert(try job.checkKey(job.goal)) }
                        job.mayReadNext = try continuing && turn.canReadNext(for: job)
                        job.previous = job.result
                        job.previousCall = job.resultCall
                        job.result = nil
                        job.resultCall = nil
                        job.goal = goal
                        job.fixedGoal = nil
                        let updated = try await store.updateSubagent(claim, event: .followUp(job.progress.id),
                                                                     job: continuing ? job : nil)
                        guard let next = updated.first(where: { $0.id == job.progress.id }),
                              next.stage == .queued, next.round == job.progress.round + 1 else { throw ObsoleteAttempt() }
                        job.progress = next
                        jobs[slot] = job
                        group.addTask { [current, job] in try await current.execute(job) }
                    }
                }
            }
            try Task.checkCancellation()
            guard jobs.allSatisfy({ $0.progress.isFinished }) else { throw ObsoleteAttempt() }
            return jobs
        }
    }
}
