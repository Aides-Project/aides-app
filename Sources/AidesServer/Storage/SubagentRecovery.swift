import AidesCore
import Foundation

extension ServerState {
    /// Only a visible, completed answer can carry this positive assertion.
    /// A missing record must not be presented as proof of an empty team.
    func confirmedNoSubtasksDispatched(_ task: UUID) -> Bool? {
        guard context.traces[task]?.completedAtRevision != nil, noAssistantLaunchRecorded(task),
              runs.first(where: { $0.id == task })?.status == .completed else { return nil }
        return true
    }

    /// The same evidence is available to the host before the final handoff.
    /// Count every attempt, even when the public progress rows have expired.
    func noAssistantLaunchRecorded(_ task: UUID) -> Bool {
        guard let pin = context.requests[task], pin.continuingTeam, let count = pin.teamCallCount,
              pin.needsNewApproval != true, pin.steering.sequence == 0, pin.pendingQuestion == nil,
              context.forgotten[task] == nil, context.forgotten[pin.origin] == nil, context.mail[task] == nil,
              let attempt = pin.attemptID, let basis = pin.basis,
              let run = runs.first(where: { $0.id == task }), run.status == .running || run.status == .completed,
              let chat = app.chats.first(where: { $0.id == run.chatID && $0.archivedAt == nil }),
              let scope = try? resolve(chat), pin.accepts(scope),
              let input = try? run.acceptedInput(in: chat, request: pin), input.message.privateReplyExpiry == nil,
              (try? pin.checkTeamInput(input.message.text, local: basis.target.provider.isLocal)) != nil
        else { return false }
        var total = 0, plans = 0, answers = 0
        for call in context.calls.values where call.taskID == task {
            guard call.dispatchedAt != nil, call.receivedAt != nil, call.format == 1,
                  call.subagent == nil, call.subagentSeal == nil, call.teamResultDigest == nil,
                  call.operationReview == nil else { return false }
            total += 1
            switch call.purpose {
            case .lookup:
                guard call.modelID == pin.modelID else { return false }
                plans += 1
            case .reply:
                guard call.modelID == pin.modelID, call.attemptID == attempt else { return false }
                answers += 1
            case .review:
                guard call.modelID == pin.reviewModelID else { return false }
            case .title, .summary, .extraction:
                guard run.status == .completed else { return false }
            }
        }
        guard total == count, plans == (pin.lookupCount ?? 0) else { return false }
        if run.status == .running { return answers == 0 }
        guard answers == 1, context.traces[task]?.completedAtRevision != nil,
              chat.messages.indices.contains(input.index + 1) else { return false }
        let answer = chat.messages[input.index + 1]
        return answer.id == task && answer.role == .assistant && answer.privateReplyExpiry == nil
    }
}

extension ContextRows {
    /// Count the actual handoffs, including a local review and any prior
    /// attempts of this worker. A pending or unmetered handoff has unknown
    /// tokens. Coordinator and final answer requests belong to the parent.
    func meteredChildren(_ rows: [SubagentProgress], task: UUID) -> [SubagentProgress] {
        guard rows.first?.continuing == true else { return rows }
        struct Usage {
            var calls = 0
            var input: Int? = 0
            var output: Int? = 0

            static func adding(_ amount: Int?, to sum: Int?) -> Int? {
                guard let sum, let amount, amount >= 0, amount <= Int.max - sum else { return nil }
                return sum + amount
            }
        }
        var usage = [UUID: Usage]()
        for call in calls.values where call.taskID == task && call.dispatchedAt != nil {
            guard let id = call.subagent?.id else { continue }
            var total = usage[id] ?? Usage()
            total.calls += 1
            total.input = Usage.adding(call.receivedAt == nil ? nil : call.inputTokens, to: total.input)
            total.output = Usage.adding(call.receivedAt == nil ? nil : call.outputTokens, to: total.output)
            usage[id] = total
        }
        return rows.map { row in
            var current = row
            let amount = usage[row.id]
            current.account(modelCalls: amount?.calls ?? 0, inputTokens: amount?.input, outputTokens: amount?.output)
            return current
        }
    }
}

/// The v14 inbox exists only while its parent may continue. It holds bounded
/// worker assignments and verified findings. Original messages, documents,
/// component bytes and provider requests are never copied into it.
private struct TeamInbox: Codable {
    let task: UUID
    let grant: String
    var attempt: UUID
    var checkpoint: String
    var jobs: [SubagentJob]

    static func grant(_ pin: ContextRequest) throws -> String {
        guard pin.continuingTeam, let basis = pin.basis else { throw CheckpointError() }
        return try TaskBasis.fingerprint([
            "team/2", pin.scope.workspaceID.uuidString, pin.scope.chatID.uuidString, pin.taskID.uuidString,
            pin.origin.uuidString, pin.deviceID.uuidString, TaskBasis.fingerprint(basis),
            TaskBasis.fingerprint(pin.credentialRevision)
        ])
    }

    private func received(_ key: UUID, by worker: UUID, pin: ContextRequest,
                          in state: ServerState) throws -> (call: ModelCallRecord, round: Int) {
        guard let call = state.context.calls[key], call.taskID == task, call.modelID == pin.modelID,
              call.format == 1, call.operationReview == nil, call.purpose == .lookup,
              let dispatch = call.subagent, dispatch.id == worker, dispatch.round > 0,
              dispatch.researchSource == nil, call.dispatchedAt != nil, call.receivedAt != nil,
              try dispatch.seal(id: key, record: call, pin: pin) == call.subagentSeal
        else { throw CheckpointError() }
        return (call, dispatch.round)
    }

    /// A report is reusable only as the response to this child's own charged
    /// call. Its citations will also be checked against the newly fitted source
    /// before use. Never accept a report supplied by a sibling or coordinator.
    func verify(_ job: SubagentJob, in state: ServerState) throws {
        guard let pin = state.context.requests[task], let basis = pin.basis, job.progress.continuing,
              job.progress.local == basis.target.provider.isLocal, !job.requestedPage,
              (job.result != nil) == (job.progress.stage == .completed),
              (job.previous != nil) == (job.previousCall != nil),
              (job.result != nil) == (job.resultCall != nil) else { throw CheckpointError() }
        if let fixed = job.fixedGoal {
            guard job.progress.local == (fixed == .checkDocument),
                  job.progress.local || pin.hasAPIDocumentChecks,
                  case .document(let id) = job.material, let ordinal = job.progress.sourceOrdinal,
                  let sources = pin.selection?.documents, ordinal > 0, ordinal <= sources.count,
                  sources[ordinal - 1] == id, job.goal.utf8.elementsEqual(fixed.rawValue.utf8)
            else { throw CheckpointError() }
        }
        try CloudBoundary.validate(job.goal, local: job.progress.local)
        if let key = job.invalidReportCall {
            // Malformed output need not have a JSON digest. The original
            // attempt is sealed into its receipt, even after ownership changes.
            let failed = try received(key, by: job.progress.id, pin: pin, in: state)
            guard key != job.previousCall, key != job.resultCall else { throw CheckpointError() }
            if let correction = job.correctionRound {
                guard correction > 1, failed.round == correction - 1, correction <= job.progress.round,
                      correction != job.progress.round || (!job.mayReadNext && job.progress.continuation == .followUp)
                else { throw CheckpointError() }
            } else {
                guard failed.round == job.progress.round, job.progress.stage == .failed,
                      job.progress.failure == .unverified else { throw CheckpointError() }
            }
        } else if job.correctionRound != nil { throw CheckpointError() }
        for (report, key) in [(job.result, job.resultCall), (job.previous, job.previousCall)] {
            guard let report, let key else { continue }
            let body: [String: CJ] = ["report": .string(report.report),
                                      "quotes": .array(report.quotes.map { .string($0.text) })]
            let receipt = try received(key, by: job.progress.id, pin: pin, in: state)
            guard key == job.resultCall ? receipt.round == job.progress.round : receipt.round < job.progress.round,
                  try TaskBasis.fingerprint(body) == receipt.call.teamResultDigest else { throw CheckpointError() }
            try CloudBoundary.validate(([report.report] + report.quotes.map(\.text)).joined(separator: "\n"),
                                       local: job.progress.local)
        }
    }

    /// Preserve the assignment in the private checkpoint. Neither a failed
    /// output nor a request to correct it may supply a new goal or source.
    mutating func recordFailureOrCorrection(_ job: SubagentJob, at index: Int, row: SubagentProgress,
                                            in state: ServerState) throws {
        var kept = jobs[index]
        guard let key = job.invalidReportCall,
              job.progress.id == kept.progress.id, job.progress.round == kept.progress.round,
              job.progress.continuing, job.progress.local == kept.progress.local,
              job.progress.ordinal == kept.progress.ordinal, job.progress.source == kept.progress.source,
              job.progress.sourceOrdinal == kept.progress.sourceOrdinal,
              job.material == kept.material, job.messageSource == kept.messageSource,
              job.locations == kept.locations, job.fixedGoal == kept.fixedGoal,
              job.goal.utf8.elementsEqual(kept.goal.utf8),
              job.priorChecks == kept.priorChecks, job.previous == kept.previous,
              job.previousCall == kept.previousCall, !job.requestedPage,
              job.result == nil, job.resultCall == nil else { throw CheckpointError() }
        if row.stage == .queued {
            guard kept.canCorrect, kept.invalidReportCall == key, job.correctionRound == row.round,
                  !job.mayReadNext else { throw CheckpointError() }
            let charged = state.context.calls.values.filter { $0.taskID == task && $0.subagent?.id == row.id }
            guard charged.count == kept.progress.modelCalls,
                  charged.allSatisfy({ $0.dispatchedAt != nil && $0.receivedAt != nil })
            else { throw UnconfirmedEffect() }
            kept.correctionRound = row.round
            kept.mayReadNext = false
        } else {
            // A corrected or followed-up worker may itself return a malformed
            // report. Replace eligibility only with this round's own receipt.
            // Validate the prior receipt before replacing its private pointer.
            try verify(kept, in: state)
            guard kept.invalidReportCall != key, job.correctionRound == nil,
                  state.context.calls[key]?.attemptID == attempt else { throw CheckpointError() }
            kept.invalidReportCall = key
            kept.correctionRound = nil
        }
        kept.progress = row
        try verify(kept, in: state)
        jobs[index] = kept
    }
}

extension TaskLedger {
    private func inbox(_ prior: TaskSummary, pin: ContextRequest) throws -> TeamInbox {
        guard let digest = prior.teamDigest,
              let bytes = try tx.rows("SELECT payload FROM subagent_v2 WHERE task=?", [.id(pin.taskID)]).first,
              LocalImport.digest(bytes) == digest,
              let inbox = try? decoder.decode(TeamInbox.self, from: bytes),
              inbox.task == pin.taskID, inbox.attempt == prior.subagentAttempt,
              inbox.checkpoint == prior.checkpointDigest, try inbox.grant == TeamInbox.grant(pin),
              SubagentProgress.valid(inbox.jobs.map(\.progress), status: .running),
              inbox.jobs.first?.progress.continuing == true else { throw CheckpointError() }
        return inbox
    }

    private func save(_ inbox: TeamInbox, rows: [SubagentProgress]) throws -> String {
        guard inbox.jobs.map(\.progress) == rows, SubagentProgress.valid(rows, status: .running)
        else { throw CheckpointError() }
        let bytes = try encoder.encode(inbox)
        try tx.write("INSERT OR REPLACE INTO subagent_v2 VALUES (?,?)", [.id(inbox.task), .blob(bytes)])
        return LocalImport.digest(bytes)
    }

    /// The parent has just recorded the source checkpoint in this same
    /// transaction. A page is committed together with its worker's new round.
    func saveTeamJobs(_ jobs: [SubagentJob]?, event: TaskProgress, state: ServerState) throws -> String? {
        guard let jobs, !jobs.isEmpty else { return nil }
        let task = event.taskID
        guard let pin = state.context.requests[task], pin.continuingTeam, pin.permitsSubagents,
              let attempt = event.attemptID, attempt == pin.attemptID,
              let previous = try summary(task), previous.subagentAttempt == attempt,
              let rows = event.subagents, let old = previous.display.subagents,
              rows.count == old.count,
              let evidence = try tx.rows("SELECT payload FROM sync_v1_checkpoint WHERE task=?", [.id(task)]).first
        else { throw CheckpointError() }

        let digest = LocalImport.digest(evidence)
        var box: TeamInbox
        if previous.teamDigest == nil {
            guard jobs.count == rows.count, old == rows,
                  rows.allSatisfy({ $0.round == 1 && ($0.stage == .queued || $0.stage == .cancelled) })
            else { throw CheckpointError() }
            box = try TeamInbox(task: task, grant: TeamInbox.grant(pin), attempt: attempt,
                                checkpoint: digest, jobs: jobs)
            for index in jobs.indices {
                let job = jobs[index]
                guard job.progress.id == rows[index].id, job.progress.ordinal == rows[index].ordinal,
                      job.progress.source == rows[index].source, job.progress.sourceOrdinal == rows[index].sourceOrdinal,
                      job.previous == nil, job.invalidReportCall == nil, job.correctionRound == nil
                else { throw CheckpointError() }
                box.jobs[index].progress = rows[index]
                try box.verify(box.jobs[index], in: state)
            }
        } else {
            box = try inbox(previous, pin: pin)
            guard jobs.count == 1, let updated = jobs.first,
                  let index = old.firstIndex(where: { $0.id == updated.progress.id }),
                  old[index].stage == .running, rows[index].stage == .queued,
                  rows[index].continuation == .page, rows[index].round == old[index].round + 1,
                  box.jobs.map(\.progress) == old else { throw CheckpointError() }
            let source = box.jobs[index]
            let next = try TaskBasis.fingerprint(["read": CJ.string("next")])
            guard source.material == updated.material, source.goal == updated.goal,
                  source.messageSource == updated.messageSource,
                  !source.correctingReport,
                  source.invalidReportCall == updated.invalidReportCall, source.correctionRound == updated.correctionRound,
                  updated.locations.isStrictSuperset(of: source.locations),
                  state.context.calls.values.contains(where: {
                      $0.taskID == task && $0.attemptID == attempt && $0.modelID == pin.modelID &&
                          $0.subagent?.id == source.progress.id && $0.subagent?.round == source.progress.round &&
                          $0.purpose == .lookup && $0.receivedAt != nil && $0.teamResultDigest == next
                  }) else { throw CheckpointError() }
            box.jobs[index] = updated
            box.checkpoint = digest
            for i in rows.indices { box.jobs[i].progress = rows[i] }
            try box.verify(box.jobs[index], in: state)
        }
        return try save(box, rows: rows)
    }

    /// Publish the charge in the same transaction as the handoff. No report
    /// or token count is inferred from the fact that the call was sent.
    func recordTeamDispatch(_ call: ModelCallRecord, state: ServerState) throws {
        guard let pin = state.context.requests[call.taskID], pin.continuingTeam,
              let worker = call.subagent, let child = worker.id,
              let previous = try summary(call.taskID),
              previous.display.status == .running,
              previous.display.attemptID == call.attemptID,
              previous.subagentAttempt == call.attemptID,
              let rows = previous.display.subagents,
              rows.contains(where: { $0.id == child && $0.round == worker.round && $0.stage == .running })
        else { throw ObsoleteAttempt() }
        var box = try inbox(previous, pin: pin)
        guard box.jobs.map(\.progress) == rows, let assigned = box.jobs.first(where: { $0.progress.id == child })
        else { throw CheckpointError() }
        if assigned.invalidReportCall != nil { try box.verify(assigned, in: state) }
        let next = state.context.meteredChildren(rows, task: call.taskID)
        for index in next.indices { box.jobs[index].progress = next[index] }
        let digest = try save(box, rows: next)
        try publishTeam(next, after: previous, teamDigest: digest)
    }

    /// Mutate only the intended inbox entry. Concurrent workers can settle
    /// in either order; the last transaction sees the preceding worker's data.
    func transitionTeam(_ change: SubagentEvent, job: SubagentJob?, children: [SubagentProgress],
                        after previous: TaskSummary, state: ServerState) throws -> String? {
        guard children.first?.continuing == true else {
            guard job == nil else { throw ObsoleteAttempt() }
            return nil
        }
        guard let pin = state.context.requests[previous.display.taskID], pin.continuingTeam else {
            throw ObsoleteAttempt()
        }
        if case .spawn = change {
            guard previous.subagentAttempt == nil, previous.teamDigest == nil,
                  previous.display.subagents == nil, job == nil else { throw ObsoleteAttempt() }
            return nil
        }
        // A stop can win while the first source is still being verified.
        if case .finish(_, .cancelled, _) = change, previous.teamDigest == nil { return nil }
        var box = try inbox(previous, pin: pin)
        guard box.jobs.map(\.progress) == previous.display.subagents, box.jobs.count == children.count
        else { throw CheckpointError() }
        switch change {
        case .failure(let id, .unverified, _) where job != nil, .correct(let id):
            guard let job, let index = children.firstIndex(where: { $0.id == id }) else { throw CheckpointError() }
            try box.recordFailureOrCorrection(job, at: index, row: children[index], in: state)
        case .finish(let id, .completed, _), .followUp(let id):
            guard let job, let index = children.firstIndex(where: { $0.id == id }),
                  job.progress.id == id else { throw CheckpointError() }
            let prior = box.jobs[index]
            guard prior.material == job.material, prior.messageSource == job.messageSource,
                  prior.invalidReportCall == job.invalidReportCall, prior.correctionRound == job.correctionRound,
                  prior.locations == job.locations else { throw CheckpointError() }
            if case .followUp = change {
                guard job.fixedGoal == nil, prior.resultCall != nil,
                      job.previousCall == prior.resultCall else { throw CheckpointError() }
            } else {
                guard prior.fixedGoal == job.fixedGoal, prior.goal.utf8.elementsEqual(job.goal.utf8),
                      prior.previousCall == job.previousCall,
                      let key = job.resultCall, state.context.calls[key]?.attemptID == box.attempt
                else { throw CheckpointError() }
            }
            box.jobs[index] = job
            box.jobs[index].progress = children[index]
            try box.verify(box.jobs[index], in: state)
        case .nextPage, .spawn: throw ObsoleteAttempt()
        default:
            guard job == nil else { throw ObsoleteAttempt() }
        }
        for index in children.indices { box.jobs[index].progress = children[index] }
        return try save(box, rows: children)
    }

    /// The attempt fence changes only after all private and public records
    /// agree. An outstanding handoff or missing proof is never retried as if
    /// it were an unstarted assignment.
    func resumeTeam(_ claim: ClaimedReply, state: ServerState) throws -> [SubagentJob]? {
        guard let pin = state.context.requests[claim.run.id], pin.continuingTeam else { return nil }
        let previous = try parent(claim, in: state)
        guard pin.permitsSubagents, pin.steering.sequence == 0, pin.pendingQuestion == nil,
              let model = state.replyProfile(for: claim.run) else { throw ObsoleteAttempt() }
        try claim.validate(in: state, model: model)
        let calls = state.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
        if calls.contains(where: { $0.receivedAt == nil || $0.purpose == .reply }) { throw UnconfirmedEffect() }
        guard previous.teamDigest != nil else {
            guard previous.subagentAttempt == nil, !calls.contains(where: { $0.subagent != nil })
            else { throw UnconfirmedEffect() }
            return nil
        }
        guard previous.subagentAttempt != claim.owner.attemptID, previous.display.subagents == nil,
              let checkpoint = try resumeCheckpoint(claim, in: state), let evidence = checkpoint.evidence,
              checkpoint.device == pin.deviceID else { throw CheckpointError() }
        _ = try evidence.checked(for: pin)
        var box = try inbox(previous, pin: pin)
        for index in box.jobs.indices {
            let job = box.jobs[index]
            try box.verify(job, in: state)
            guard !job.progress.isFinished else { continue }
            guard !calls.contains(where: {
                $0.subagent?.id == job.progress.id && $0.subagent?.round == job.progress.round
            }) else { throw UnconfirmedEffect() }
            box.jobs[index].progress.requeueUndispatched()
        }
        let rows = state.context.meteredChildren(box.jobs.map(\.progress), task: claim.run.id)
        for index in rows.indices {
            // A vanished call must not turn a sent correction into an
            // apparently undispatched round on restart.
            guard rows[index].modelCalls == box.jobs[index].progress.modelCalls else { throw UnconfirmedEffect() }
            box.jobs[index].progress = rows[index]
        }
        box.attempt = claim.owner.attemptID
        let digest = try save(box, rows: rows)
        try publishTeam(rows, after: previous, teamDigest: digest)
        return box.jobs
    }
}

extension StateStore where State == ServerState {
    func resumeSubagents(_ claim: ClaimedReply) throws -> [SubagentJob]? {
        try auxiliary { state, tx in
            try Task.checkCancellation()
            return try TaskLedger(tx).resumeTeam(claim, state: state)
        }
    }
}
