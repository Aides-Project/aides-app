import AidesCore
import Foundation

extension ServerState {
    /// An ordinal identifies a row in a previously displayed list. A question
    /// about just one row does not renumber the earlier list. A different search
    /// or a free-form turn ends that reference scope.
    func homeOverviewDetail(_ query: HomeOverviewQuery, conversation: HomeAgentConversation,
                            items: [HomeAgentItem], device: UUID, now: Date) -> HomeOverviewPage {
        for turn in conversation.turns.reversed() {
            let versions = turn.itemVersions ?? []
            let tasks = turn.tasks ?? []
            let count = max(versions.count, tasks.count)
            if count == 1, HomeOverviewQuery(turn.question).focus == .detail {
                // An ordinal can refer back to a list, but a vague comparison
                // cannot silently promote one page to the entire search.
                if !query.positions.isEmpty { continue }
                if query.compare { return .init(.choose) }
            }
            guard count > 0, count <= HomeOverviewPage.limit else { break }
            if query.compare && query.positions.isEmpty && count < 2 { return .init(.choose) }
            var positions = query.positions
            if positions.isEmpty {
                guard count == 1 || query.compare else { break }
                positions = Array(0..<count)
            }
            var rows: [HomeOverviewRow] = []
            for index in positions {
                guard index < count else { return .init(.choose) }
                if versions.indices.contains(index), !versions[index].isEmpty {
                    guard let item = items.first(where: { $0.version == versions[index] }) else { return .init(.choose) }
                    let task = item.taskID.flatMap { homeRunOffset($0) }.flatMap {
                        homeOverviewTask(at: $0, device: device, now: now)
                    }
                    rows.append(.init(item: item, task: task))
                } else {
                    guard tasks.indices.contains(index), let offset = homeRunOffset(tasks[index].taskID),
                          let task = homeOverviewTask(at: offset, device: device, now: now),
                          task.reference == tasks[index] else { return .init(.choose) }
                    // A previously running task can now have a live review.
                    // Use its current, visible Home item and pin that version.
                    let review = task.status == .waiting ? items.first { $0.taskID == task.reference.taskID } : nil
                    guard task.status != .waiting || review != nil else { return .init(.choose) }
                    rows.append(.init(item: review, task: task))
                }
            }
            var page = HomeOverviewPage(.detail, rows: rows)
            page.priorPositions = query.positions
            return page
        }
        return .init(.choose)
    }
}
