import AidesCore
import Foundation

extension ServerState {
    /// A brief answer to a choice applies to the last complete named
    /// result only. Return an absolute position so the normal search
    /// rechecks the entire ordered membership and all versions, including
    /// the unselected rows, before projecting a single task.
    func resolveHomeChoice(_ query: inout HomeOverviewQuery, intent: HomeListIntent,
                           record: HomeAgentLedger.Conversation?, conversation: HomeAgentConversation,
                           device: UUID, now: Date) {
        guard !intent.quoted, !query.compare, !query.replyCheck, !query.retryAdvice,
              query.positionPage == nil, query.deviceRole == nil, query.absolutePosition == nil,
              query.focus == .general || query.focus == .detail else { return }
        let text = intent.language.text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let pair: Int?
        switch text {
        case "前者", "选前者", "the former", "former": pair = 0
        case "后者", "选后者", "the latter", "latter": pair = 1
        default: pair = nil
        }
        guard let cursor = record?.overviewCursor, record?.overviewScope?.partial == false,
              cursor.page == conversation.turns.count - 1, (2...3).contains(cursor.shown),
              conversation.turns.indices.contains(cursor.search),
              HomeWorkspaceLanguage.subject(conversation.turns[cursor.search].question).label != nil,
              let refs = conversation.turns.last?.tasks, refs.count == cursor.shown else {
            if pair != nil && (record?.generalTail ?? 0) == 0 && record?.generalIndices?.isEmpty != false {
                query.focus = .choose
            }
            return
        }
        let position: Int
        if let pair {
            guard refs.count == 2 else { query.focus = .choose; return }
            position = pair
        } else if query.positions.count == 1, let rank = query.positions.first {
            position = rank
        } else {
            guard query.focus == .general, !text.isEmpty, !intent.explainsProcess, !intent.independentReason else { return }
            // Only accept a unique alias shown in these same candidates.
            // Never treat a guessed substring as a source or a new filter.
            let matching = refs.indices.filter { index in
                guard let offset = homeRunOffset(refs[index].taskID),
                      let task = homeOverviewTask(at: offset, device: device, now: now),
                      let alias = task.origin else { return false }
                return alias.lowercased() == text
            }
            guard !matching.isEmpty else { return }
            guard matching.count == 1, let rank = matching.first else { query.focus = .choose; return }
            position = rank
        }
        guard refs.indices.contains(position) else { query.focus = .choose; return }
        query.positions = []
        query.absolutePosition = position
        query.focus = .detail
    }

    /// An ordinal identifies a row in a previously displayed list. A question
    /// about just one row does not renumber the earlier list. A different search
    /// or a free-form turn ends that reference scope.
    func homeOverviewDetail(_ query: HomeOverviewQuery, conversation: HomeAgentConversation,
                            items: [HomeAgentItem], device: UUID, now: Date,
                            replySelection: Int? = nil) -> HomeOverviewPage {
        let cursor = homeAgent?.conversations.first { $0.owner == device && $0.value.id == conversation.id }?.overviewCursor
        var turns = conversation.turns[...]
        if let replySelection {
            guard turns.indices.contains(replySelection), query.positions.isEmpty, !query.compare, !query.currentPage,
                  turns[replySelection].tasks?.count == 1 else { return .init(.choose) }
            turns = turns[replySelection...replySelection]
        } else if (!query.positions.isEmpty || query.currentPage), let cursor {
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
