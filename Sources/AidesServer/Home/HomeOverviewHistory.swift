import AidesCore
import Foundation

extension ServerState {
    /// Offsets are transient. After reopening, locate all pinned runs once
    /// instead of repeating an unindexed search on every future write.
    mutating func restoreHomeOverviewOffsets(in ledger: HomeAgentLedger) {
        guard context.homeRunOffsets.isEmpty else { return }
        var needed = Set<UUID>()
        for record in ledger.conversations {
            if let totals = record.totals {
                for aggregate in totals.values { needed.formUnion(aggregate.tasks) }
            }
            for turn in record.value.turns {
                for pin in turn.tasks ?? [] { needed.insert(pin.taskID) }
            }
        }
        guard !needed.isEmpty else { return }
        for index in runs.indices.reversed() {
            let id = runs[index].id
            if needed.remove(id) != nil { context.homeRunOffsets[id] = index }
            if needed.isEmpty { break }
        }
    }

    /// While stopped consult only existing revocation metadata. Do not
    /// retrieve chat bodies, classify tasks, or create observation work.
    func homeOverviewGrantsRetained(_ record: HomeAgentLedger.Conversation) -> Bool {
        record.value.turns.allSatisfy { turn in
            (turn.tasks ?? []).allSatisfy { pin in
                guard let run = homeRetainedRun(pin.taskID), run.chatID == pin.chatID,
                      run.inputMessageID == pin.messageID, run.handoffID == nil,
                      context.traces[pin.taskID]?.restricted != true else { return false }
                return true
            }
        }
    }

    /// A paused turn is indivisible. Keep its old pins private and validate
    /// every other task normally, including revocations outside that scope.
    /// Never migrate a partially resolved set of legacy pins.
    func homeOverviewTemporarilyHidden(_ record: HomeAgentLedger.Conversation) -> Bool {
        guard disabledMemory?.isEmpty == false else { return false }
        return record.value.turns.contains { turn in
            turn.tasks?.contains { homeTaskPaused($0.taskID) } == true
        }
    }

    /// A history projection is not an authorization to act. Resolve one
    /// freshly permitted run per stable identity. The strict version check
    /// remains mandatory for opening or committing a new answer.
    func homeOverviewHistory(_ record: HomeAgentLedger.Conversation, now: Date,
                             retainingPaused: Bool = false, cache: inout [UUID: HomeOverviewTask]) -> [UUID: HomeOverviewTask]? {
        var resolved: [UUID: HomeOverviewTask] = [:]
        for turn in record.value.turns {
            for pin in turn.tasks ?? [] {
                if retainingPaused && homeTaskPaused(pin.taskID) { continue }
                if cache[pin.taskID] == nil {
                    guard let index = homeRunOffset(pin.taskID),
                          let task = homeOverviewTask(at: index, device: record.owner, now: now) else { return nil }
                    cache[pin.taskID] = task
                }
                guard let task = cache[pin.taskID], task.reference.chatID == pin.chatID,
                      task.reference.messageID == pin.messageID else { return nil }
                resolved[pin.taskID] = task
                if let access = record.taskAccess?[pin.version] {
                    guard access == task.authorization else { return nil }
                } else if task.reference != pin {
                    return nil
                }
            }
        }
        return resolved
    }
}

extension HomeAgentLedger.Conversation {
    /// Apply updates only to the transient copy. Replaying or reopening this
    /// conversation must not acknowledge an update or edit the old answer.
    func projecting(_ current: [UUID: HomeOverviewTask]) -> HomeAgentConversation {
        var result = value
        if let totals {
            for aggregate in totals.values where aggregate.paused { aggregate.withdraw(from: &result) }
        }
        guard !current.isEmpty else { return result }
        for index in result.turns.indices {
            guard let pins = value.turns[index].tasks else { continue }
            var changed = Set<UUID>()
            let latest = pins.map { pin in
                guard let task = current[pin.taskID], task.reference != pin else { return pin }
                changed.insert(pin.taskID)
                return task.reference
            }
            guard !changed.isEmpty else { continue }
            result.turns[index].tasks = latest
            result.turns[index].updatedTaskIDs = changed
        }
        return result
    }
}
