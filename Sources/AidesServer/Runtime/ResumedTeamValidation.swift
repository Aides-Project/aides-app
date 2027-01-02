import AidesCore
import Foundation

extension TurnPreparation {
    /// Never persist an assignment that would send another worker's source.
    /// The original one-shot path has no resumable assignments.
    func validateTeam(_ jobs: inout [SubagentJob], turn: inout TurnSession, model: ModelProfile) async throws {
        guard turn.request.continuingTeam else { return }
        let parent = try turn.plan(.reply, model: model)
        try DispatchPolicy(claim: claim, model: model, plan: parent, registry: registry)
            .validate(await gateway.store.snapshot())
        let live = try await gateway.store.subagents(claim)
        guard live.count == jobs.count else { throw ObsoleteAttempt() }
        for index in jobs.indices {
            let row = live[index]
            guard row.id == jobs[index].progress.id, row.continuing, row.round == 1,
                  row.stage == .queued || row.stage == .cancelled else { throw ObsoleteAttempt() }
            let validSource = try row.stage == .queued && turn.validTeamSource(for: jobs[index])
            let validGoal = validSource && jobs[index].permitsAssignment(in: parent)
            #if DEBUG
            let reason = row.stage == .cancelled ? "alreadyCancelled" :
                (!validSource ? "sourceInvalid" : (validGoal ? "accepted" : "goalDenied"))
            SubagentProtocol.observeValidation?(row.id, row.ordinal, row.round, reason)
            #endif
            if validGoal { continue }

            // Close only the invalid branch. The coordinator sees its
            // status, never the rejected goal or any synthetic finding.
            let closed = try await gateway.store.updateSubagent(claim, event: .finish(row.id, .cancelled))
            jobs[index].progress = closed[index]
            jobs[index].goal = ""
            jobs[index].fixedGoal = nil
            jobs[index].mayReadNext = false
        }
    }

    /// Runs after the parent has re-opened the exact, versioned evidence
    /// receipt. A ledger entry alone is never proof of current source access.
    func resumeTeam(turn: inout TurnSession, model: ModelProfile) async throws -> [SubagentJob] {
        guard turn.request.continuingTeam, turn.request.permitsSubagents else { return [] }
        guard var jobs = try await gateway.store.resumeSubagents(claim) else { return [] }
        guard !jobs.isEmpty, turn.request.basis?.target == TaskBasis.Model(model),
              SubagentProgress.valid(jobs.map(\.progress), status: .running) else { throw CheckpointError() }

        // This also keeps the approved references' original citation numbers
        // when a progress or incomplete-coverage block precedes them. The
        // caller finishes planning rather than requesting another team.
        turn.allowsDelegation = true
        let parent = try turn.plan(.reply, model: model)
        try DispatchPolicy(claim: claim, model: model, plan: parent, registry: registry)
            .validate(await gateway.store.snapshot())
        for index in jobs.indices {
            try Task.checkCancellation()
            let job = jobs[index]
            let row = job.progress
            guard row.continuing, row.local == model.kind.isLocal, !job.requestedPage,
                  (row.stage == .completed) == (job.result != nil),
                  (job.result == nil) == (job.resultCall == nil),
                  (job.previous == nil) == (job.previousCall == nil),
                  row.isFinished || row.stage == .queued else { throw CheckpointError() }
            if row.isFinished && !job.canCorrect && job.result == nil && job.previous == nil { continue }
            guard try turn.validTeamSource(for: job), job.permitsAssignment(in: parent) else {
                throw CheckpointError()
            }
            try job.verifyQuotes(in: parent)
            // An old hint cannot grant another page. Rebuild the cursor from
            // this worker's own validated material and its read receipts.
            jobs[index].mayReadNext = try !job.correctingReport && turn.canReadNext(for: job)
        }
        return jobs
    }
}

extension SubagentJob {
    /// Match every byte to the same assigned original again. Never reassign
    /// a quotation to a sibling just because the wording is identical.
    func verifyQuotes(in parent: ContextPlan) throws {
        let references = try references(in: parent)
        let sources = try references.isEmpty
            ? SubagentMessage(parent.input.currentMessage.text).quoteSources(messageSource ?? "message")
            : references.map { ($0.citation, $0.text) }
        for report in [previous, result].compactMap({ $0 }) {
            let raw = CJ.object([
                "report": .string(report.report),
                "quotes": .array(report.quotes.map { .string($0.text) })
            ])
            let parsed = try SubagentProtocol.report(SubagentProtocol.json(raw), sources: sources, local: progress.local,
                                                       continuing: progress.continuing)
            guard parsed == report else { throw CheckpointError() }
        }
    }
}
