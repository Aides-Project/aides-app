import AidesCore
import Foundation
import Vapor

/// Each mutation names just its own child. The store merges it with the last
/// committed snapshot so a sibling completing out of order cannot lose a result.
enum SubagentEvent: Sendable {
    case spawn([SubagentProgress])
    case start(UUID, round: Int = 1)
    case finish(UUID, SubagentProgress.Stage, round: Int = 1)
    case failure(UUID, SubagentProgress.Failure, round: Int)
    case followUp(UUID)
    case correct(UUID)
    case nextPage(UUID)

    func advancing(_ old: [SubagentProgress], at now: Date, sentToCloud: Bool = false,
                   continuing: Bool = false) throws -> [SubagentProgress] {
        var next = old
        switch self {
        case .spawn(let items):
            guard !items.isEmpty, items.allSatisfy({ $0.round == 1 && $0.stage == .queued }) else {
                throw ObsoleteAttempt()
            }
            next.append(contentsOf: items)
        case let .start(id, round):
            guard let index = old.firstIndex(where: { $0.id == id && $0.round == round }) else {
                throw ObsoleteAttempt()
            }
            next[index].start(at: now)
        case let .finish(id, stage, round):
            guard let index = old.firstIndex(where: { $0.id == id && $0.round == round }) else {
                throw ObsoleteAttempt()
            }
            next[index].finish(stage, at: now, sentToCloud: sentToCloud)
        case let .failure(id, detail, round):
            guard let index = old.firstIndex(where: { $0.id == id && $0.round == round }) else {
                throw ObsoleteAttempt()
            }
            next[index].finish(.failed, at: now, failure: detail)
        case .nextPage(let id):
            guard let index = old.firstIndex(where: { $0.id == id && $0.stage == .running && (continuing || $0.round == 1) })
            else { throw ObsoleteAttempt() }
            // Transition directly to the next inference. Only the next
            // queued state is visible, never an intermediate success.
            next[index].continueReading()
        case .followUp(let id):
            guard let index = old.firstIndex(where: { $0.id == id }) else { throw ObsoleteAttempt() }
            next[index].followUp()
        case .correct(let id):
            guard continuing, let index = old.firstIndex(where: { $0.id == id }) else { throw ObsoleteAttempt() }
            next[index].correct()
        }
        guard next != old, next.first?.continuing == continuing,
              SubagentProgress.valid(next, status: .running) else { throw ObsoleteAttempt() }
        return next
    }
}

extension TaskLedger {
    fileprivate static func inlinePair(_ children: [SubagentProgress]) -> Bool {
        children.count == 2 && children.enumerated().allSatisfy { index, child in
            child.source == .message && child.ordinal == index + 1 && child.sourceOrdinal == child.ordinal &&
                child.round == 1 && child.continuation == nil
        }
    }

    func parent(_ claim: ClaimedReply, in state: ServerState) throws -> TaskSummary {
        let run = state.runs[try claim.index(in: state)]
        guard let previous = try summary(run.id), previous.display.workspaceID == claim.owner.workspaceID,
              previous.display.status == .running, previous.display.attemptID == claim.owner.attemptID,
              previous.display.taskID == run.id, previous.display.chatID == run.chatID, claim.chatID == run.chatID,
              previous.display.originMessageID == run.inputMessageID, claim.origin == run.inputMessageID,
              previous.display.workers == nil, previous.display.operation == nil else { throw ObsoleteAttempt() }
        if let children = previous.display.subagents {
            guard previous.subagentAttempt == claim.owner.attemptID,
                  children.first?.continuing == (state.context.requests[run.id]?.continuingTeam == true),
                  state.context.requests[run.id]?.selection?.delivery == nil || Self.inlinePair(children),
                  SubagentProgress.valid(children, status: .running) else { throw ObsoleteAttempt() }
        }
        return previous
    }

    fileprivate func runningSubagent(_ claim: ClaimedReply, id: UUID, round: Int,
                                     in state: ServerState) throws -> SubagentProgress {
        let record = try parent(claim, in: state)
        guard let pin = state.context.requests[claim.run.id], (claim.isHomeResearch ? pin.permitsResearchSubagents : pin.permitsSubagents), pin.steering.sequence == 0,
              let child = record.display.subagents?.first(where: {
                  $0.id == id && $0.round == round && $0.stage == .running
              }) else { throw ObsoleteAttempt() }
        return child
    }

    /// Cancellation and the immutable material assignment must both match
    /// inside the transaction that charges the review or provider handoff.
    func requireRunningSubagent(_ claim: ClaimedReply, id: UUID, round: Int,
                                source: String? = nil, in state: ServerState) throws {
        let child = try runningSubagent(claim, id: id, round: round, in: state)
        if state.context.requests[claim.run.id]?.selection?.delivery != nil {
            guard let index = child.sourceOrdinal, source == "I\(index)" else { throw ObsoleteAttempt() }
        }
    }

    @discardableResult
    fileprivate func record(_ change: SubagentEvent, after previous: TaskSummary, in state: ServerState,
                            job: SubagentJob? = nil, now: Date = .now) throws -> [SubagentProgress] {
        let last = previous.display
        let dispatched: Bool
        if case let .finish(id, .cancelled, round) = change {
            dispatched = state.context.sentSubagent(last.taskID, attempt: last.attemptID, id: id, round: round)
        } else { dispatched = false }
        let continuing = state.context.requests[last.taskID]?.continuingTeam == true
        let next = try change.advancing(last.subagents ?? [], at: now, sentToCloud: dispatched,
                                        continuing: continuing)
        let children = state.context.meteredChildren(next, task: last.taskID)
        let digest = try transitionTeam(change, job: job, children: children, after: previous, state: state)
        try publishTeam(children, after: previous, teamDigest: digest, now: now)
        return children
    }

    func publishTeam(_ children: [SubagentProgress], after previous: TaskSummary, teamDigest: String?,
                     now: Date = .now) throws {
        let last = previous.display
        let head = try head()
        guard last.workspaceID == head.workspaceID, last.sequence < Int.max else { throw ObsoleteAttempt() }
        var entry = JournalEntry(position: head.position + 1, previousRevision: head.revision, revision: head.revision)
        // A child's report does not itself verify a source or close a gap.
        // Only the parent's ordinary evidence loop may change these counts.
        var event = TaskProgress(workspaceID: last.workspaceID, taskID: last.taskID, chatID: last.chatID,
            originMessageID: last.originMessageID, attemptID: last.attemptID, sequence: last.sequence + 1,
            status: .running, phase: .searching, stepID: UUID(), verified: last.verified, missing: last.missing,
            reason: last.reason, date: now)
        event.subagents = children
        try append(event, to: &entry, step: previous.step, checkpointStep: previous.checkpointStep,
                   teamDigest: teamDigest)
        try commit(entry, after: head)
    }
}

private extension TaskSummary {
    func hasPriorSubagents(_ claim: ClaimedReply, in state: ServerState) -> Bool {
        if let owner = subagentAttempt { return owner != claim.owner.attemptID }
        // A journal rebuild must not make a durable handoff disappear.
        return state.context.calls.values.contains {
            $0.taskID == claim.run.id && $0.subagent != nil && $0.dispatchedAt != nil &&
                !(claim.isHomeResearch && $0.subagent?.researchSource == 0 && $0.attemptID == claim.owner.attemptID)
        }
    }
}

extension StateStore where State == ServerState {
    func subagents(_ claim: ClaimedReply) throws -> [SubagentProgress] {
        try inspect { state, tx in
            try TaskLedger(tx).parent(claim, in: state).display.subagents ?? []
        }
    }

    func hasPriorSubagents(_ claim: ClaimedReply) throws -> Bool {
        try inspect { state, tx in
            let previous = try TaskLedger(tx).parent(claim, in: state)
            return previous.hasPriorSubagents(claim, in: state)
        }
    }

    @discardableResult
    func updateSubagent(_ claim: ClaimedReply, event: SubagentEvent, job: SubagentJob? = nil) throws -> [SubagentProgress] {
        try auxiliary { state, tx in
            try Task.checkCancellation()
            let ledger = TaskLedger(tx)
            let previous = try ledger.parent(claim, in: state)
            // Revocation stops deliveries immediately. The owner can still
            // close an outstanding row without consuming or sending content.
            if case let .finish(id, .cancelled, round) = event {
                if let rows = previous.display.subagents, rows.contains(where: {
                    $0.id == id && $0.stage == .cancelled && $0.round == round
                }) { return rows }
                return try ledger.record(event, after: previous, in: state)
            }
            if let pin = state.context.requests[claim.run.id], pin.steering.sequence != 0 || pin.pendingQuestion != nil {
                throw SteeringChanged()
            }
            guard !previous.hasPriorSubagents(claim, in: state),
                  let pin = state.context.requests[claim.run.id], (claim.isHomeResearch ? pin.permitsResearchSubagents : pin.permitsSubagents), pin.steering.sequence == 0,
                  let model = state.replyProfile(for: claim.run) else { throw ObsoleteAttempt() }
            try claim.validate(in: state, model: model)
            if let delivery = pin.selection?.delivery {
                switch event {
                case .spawn(let items):
                    let calls = state.context.calls.values.filter { $0.taskID == claim.run.id }
                    guard previous.subagentAttempt == nil, previous.display.subagents == nil,
                          TaskLedger.inlinePair(items) else { throw ObsoleteAttempt() }
                    if delivery.separateChecks {
                        guard calls.isEmpty, (pin.lookupCount ?? 0) == 0 else { throw ObsoleteAttempt() }
                    } else {
                        guard calls.allSatisfy({
                            $0.attemptID == claim.owner.attemptID && $0.subagent == nil &&
                            ($0.purpose == .lookup || $0.inlineReviewFor == .lookup)
                        }), let planner = calls.first(where: { $0.purpose == .lookup }),
                            planner.modelID == pin.modelID, planner.dispatchedAt != nil, planner.receivedAt != nil,
                            try InlineComparisonChoice.lookup(digest: planner.inlineResultDigest) == .team
                        else { throw ObsoleteAttempt() }
                    }
                case .finish(let id, .completed, let round):
                    guard state.context.calls.values.contains(where: {
                        $0.taskID == claim.run.id && $0.attemptID == claim.owner.attemptID &&
                        $0.purpose == .lookup && $0.subagent?.id == id && $0.subagent?.round == round &&
                        $0.receivedAt != nil && $0.inlineResultDigest != nil
                    }) else { throw ObsoleteAttempt() }
                case .nextPage, .followUp, .correct: throw ObsoleteAttempt()
                default: break
                }
            }
            if claim.isHomeResearch {
                switch event {
                case .spawn(let items):
                    guard previous.display.subagents == nil, items.count == 2,
                          items.allSatisfy({ $0.source == .document }),
                          Set(items.compactMap(\.sourceOrdinal)) == [1, 2] else { throw ObsoleteAttempt() }
                    if pin.requiresSeparateHomeChecks {
                        // The approved fixed pair is the first step. Recovery
                        // may not recreate either row after any handoff.
                        guard previous.subagentAttempt == nil, HomeComparison.separatePair(items),
                              !state.context.calls.values.contains(where: { $0.taskID == claim.run.id })
                        else { throw ObsoleteAttempt() }
                    } else {
                        guard state.context.calls.values.contains(where: {
                            $0.taskID == claim.run.id && $0.attemptID == claim.owner.attemptID &&
                            $0.purpose == .lookup && $0.subagent?.researchSource == 0 &&
                            $0.receivedAt != nil && $0.researchResultDigest != nil
                        }) else { throw ObsoleteAttempt() }
                    }
                case .finish(let id, .completed, let round) where pin.requiresSeparateHomeChecks:
                    guard let row = previous.display.subagents?.first(where: { $0.id == id }),
                          state.context.calls.values.contains(where: {
                              $0.taskID == claim.run.id && $0.attemptID == claim.owner.attemptID &&
                              $0.modelID == pin.modelID && $0.purpose == .lookup && $0.subagent?.id == id &&
                              $0.subagent?.researchSource == row.sourceOrdinal && $0.subagent?.round == round &&
                              $0.dispatchedAt != nil && $0.receivedAt != nil && $0.researchResultDigest != nil
                          }) else { throw ObsoleteAttempt() }
                case .nextPage, .followUp, .correct: throw ObsoleteAttempt()
                default: break
                }
            }
            if case let .spawn(items) = event {
                guard items.allSatisfy({ $0.local == model.kind.isLocal }) else { throw ObsoleteAttempt() }
            }
            return try ledger.record(event, after: previous, in: state, job: job)
        }
    }

    /// Register first, then check the live attempt. Coalesced wakeups are
    /// sufficient because a stopped round can never be restarted in place.
    func waitForSubagentStop(_ claim: ClaimedReply, id: UUID?, round: Int) async throws {
        try await observingWrites { writes in
            var iterator = writes.makeAsyncIterator()
            repeat {
                try Task.checkCancellation()
                do {
                    try await self.inspect { state, tx in
                        let ledger = TaskLedger(tx)
                        if let pin = state.context.requests[claim.run.id],
                           pin.steering.sequence != 0 || pin.pendingQuestion != nil {
                            throw SteeringChanged()
                        }
                        if let id {
                            _ = try ledger.runningSubagent(claim, id: id, round: round, in: state)
                        } else {
                            _ = try ledger.parent(claim, in: state)
                        }
                    }
                } catch is ObsoleteAttempt { return }
            } while await iterator.next() != nil
            try Task.checkCancellation()
        }
    }
}

extension AidesService {
    /// Like stopping the parent, this can be requested by any paired peer.
    /// No caller can use a stale click to cancel a new attempt or follow-up.
    func cancelSubagent(_ id: UUID, child: UUID, input: SubagentCancellation, deviceID: UUID) async throws -> AppState {
        try await store.auxiliary { state, tx in
            try state.requirePairedDevice(deviceID)
            guard let workspace = state.workspaceID,
                  let task = state.runs.first(where: { $0.id == id && $0.status == .running }),
                  state.app.chats.contains(where: { $0.id == task.chatID && $0.archivedAt == nil }) else {
                throw Abort(.conflict)
            }
            let claim = ClaimedReply(owner: .init(workspaceID: workspace, taskID: id, attemptID: input.attemptID),
                                     run: task, reviewModelID: state.app.settings.reviewModelID)
            let ledger = TaskLedger(tx)
            do {
                let previous = try ledger.parent(claim, in: state)
                guard let item = previous.display.subagents?.first(where: { $0.id == child && $0.round == input.round })
                else { throw ObsoleteAttempt() }
                if item.stage != .cancelled {
                    try ledger.record(.finish(child, .cancelled, round: input.round), after: previous, in: state)
                }
            } catch is ObsoleteAttempt {
                throw Abort(.conflict, reason: "This subtask changed. Refresh its progress.")
            }
            return state.chatState(for: deviceID)
        }
    }
}

extension ContextRows {
    func sentSubagent(_ task: UUID, attempt: UUID?, id: UUID, round: Int) -> Bool {
        calls.values.contains {
            $0.taskID == task && $0.attemptID == attempt && $0.purpose == .lookup &&
                $0.subagent?.id == id && $0.subagent?.round == round && $0.dispatchedAt != nil
        }
    }
}
