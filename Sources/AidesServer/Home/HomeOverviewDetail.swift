import AidesCore
import Foundation

extension ServerState {
    /// An ordinal identifies a row in a previously displayed list. A question
    /// about just one row does not renumber the earlier list. A different search
    /// or a free-form turn ends that reference scope.
    func homeOverviewDetail(_ query: HomeOverviewQuery, conversation: HomeAgentConversation,
                            items: [HomeAgentItem], device: UUID, now: Date) -> HomeOverviewPage {
        let cursor = homeAgent?.conversations.first { $0.owner == device && $0.value.id == conversation.id }?.overviewCursor
        var turns = conversation.turns[...]
        if (!query.positions.isEmpty || query.currentPage), let cursor {
            guard turns.indices.contains(cursor.page), cursor.shown > 0,
                  query.positionPage == nil || query.positionPage == (cursor.shown - 1) / HomeOverviewPage.limit + 1
            else { return .init(.choose) }
            turns = turns[cursor.page...cursor.page]
        } else if query.currentPage || query.positionPage != nil { return .init(.choose) }
        for turn in turns.reversed() {
            let versions = turn.itemVersions ?? []
            let tasks = turn.tasks ?? []
            let count = max(versions.count, tasks.count)
            if !query.currentPage, count == 1, HomeOverviewQuery(turn.question).focus == .detail {
                // An ordinal can refer back to a list, but a vague comparison
                // cannot silently promote one page to the entire search.
                if !query.positions.isEmpty { continue }
                if query.compare { return .init(.choose) }
            }
            guard count > 0, count <= HomeOverviewPage.limit else { break }
            if query.compare && query.positions.isEmpty && count < 2 { return .init(.choose) }
            var positions = query.lastOnPage ? [count - 1] : query.positions
            if positions.isEmpty {
                guard count == 1 || query.compare || query.currentPage else { break }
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
            page.priorPositions = query.lastOnPage ? positions : query.positions
            return page
        }
        return .init(.choose)
    }
}
