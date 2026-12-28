import AidesCore
import Foundation

extension ServerState {
    /// A history projection is not an authorization to act. Resolve one
    /// freshly permitted run per stable identity. The strict version check
    /// remains mandatory for opening or committing a new answer.
    func homeOverviewHistory(_ record: HomeAgentLedger.Conversation,
                             now: Date) -> [UUID: HomeOverviewTask]? {
        var resolved: [UUID: HomeOverviewTask] = [:]
        for turn in record.value.turns {
            for pin in turn.tasks ?? [] {
                if resolved[pin.taskID] == nil {
                    guard let index = homeRunOffset(pin.taskID),
                          let task = homeOverviewTask(at: index, device: record.owner, now: now) else { return nil }
                    resolved[pin.taskID] = task
                }
                guard let task = resolved[pin.taskID], task.reference.chatID == pin.chatID,
                      task.reference.messageID == pin.messageID else { return nil }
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
        guard !current.isEmpty else { return value }
        var result = value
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
