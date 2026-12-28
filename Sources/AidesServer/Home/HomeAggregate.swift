import AidesCore
import Foundation

/// The scope digest groups all answers derived from the same ordered
/// result. Hidden members contribute only their stable IDs, never a title,
/// body, device label or a capability that could be sent to a client.
struct HomeAggregate: Codable, Equatable, Sendable {
    let tasks: Set<UUID>
    var turns: [Int: Bool] = [:] // turn index -> language was Chinese
    var paused = false

    func withdraw(from conversation: inout HomeAgentConversation) {
        for (index, chinese) in turns where conversation.turns.indices.contains(index) {
            let turn = conversation.turns[index]
            let note = chinese ? "部分来源不再可用。请重新查询以核实范围。" :
                "Some sources are no longer available. Repeat the search to check the current scope."
            var replacement = HomeAgentConversation.Turn(question: turn.question, answer: note)
            // Keep only independently authorized, previously displayed pins.
            replacement.tasks = turn.tasks
            replacement.itemVersions = turn.itemVersions
            conversation.turns[index] = replacement
        }
    }
}

extension HomeAgentLedger.Conversation {
    mutating func rememberAggregate(_ page: HomeOverviewPage, chinese: Bool, offsets: inout [UUID: Int]) {
        guard let scope = page.scope, let total = page.totalMatches, total > page.rows.count,
              page.issue == nil || page.issue == .ambiguous,
              page.hasMore || page.continuation || page.countOnly || page.replyCount != nil else { return }
        // Calendar and approval versions already have a per-viewer watch.
        sources.formUnion(page.aggregateItems)
        guard !page.aggregateTasks.isEmpty else { return }
        offsets.merge(page.aggregateTasks) { _, latest in latest }
        var aggregate = totals?[scope.digest] ?? HomeAggregate(tasks: Set(page.aggregateTasks.keys))
        aggregate.turns[value.turns.count] = chinese
        totals?[scope.digest] = aggregate
    }
}

extension HomeAgentLedger.Conversation {
    /// Pre-membership histories contain only the displayed citations. The
    /// missing members cannot be reconstructed from today's permissions.
    /// Retire only host-formatted summaries, keeping questions and live
    /// links. Non-aggregate and general turns retain their original text.
    mutating func retireUnverifiedTotals() {
        guard totals == nil else { return }
        totals = [:]
        var legacy = HomeAggregate(tasks: [])
        for (index, turn) in value.turns.enumerated() {
            let header = turn.answer.prefix { $0 != "\n" }
            let chinese = header.hasPrefix("当前可核实的匹配项共") || header.hasPrefix("可核实的 ") ||
                header.hasPrefix("提问时可核实的")
            let english = ["There are ", "There is ", "Of ", "All ", "At query time, all "].contains(where: header.hasPrefix) &&
                header.contains("verified")
            guard chinese || english else { continue }
            let query = HomeOverviewQuery(turn.question)
            let count = max(turn.tasks?.count ?? 0, turn.itemVersions?.count ?? 0)
            guard count == HomeOverviewPage.limit || query.replyCheck || query.distribution ||
                  query.focus == .more || header.contains("本页") || header.contains("This page shows") else { continue }
            legacy.turns[index] = chinese
        }
        legacy.withdraw(from: &value)
    }
}

extension ServerState {
    /// Run in the business transaction and once on startup. A read only
    /// projects suppressed turns. It never runs a workspace search, examines
    /// the other pages or interprets their messages.
    mutating func reconcileHomeAggregates() {
        guard let initial = homeAgent?.conversations else { return }
        for i in initial.indices where initial[i].totals == nil {
            homeAgent?.conversations[i].retireUnverifiedTotals()
        }
        guard let records = homeAgent?.conversations, records.contains(where: { $0.totals?.isEmpty == false }) else { return }
        if let ledger = homeAgent { restoreHomeOverviewOffsets(in: ledger) }
        var chats: [UUID: Int] = [:]
        for index in app.chats.indices { chats[app.chats[index].id] = index }
        enum Grant { case active, paused, revoked }
        var cache: [UUID: Grant] = [:]
        func grant(_ id: UUID) -> Grant {
            if let result = cache[id] { return result }
            defer { if cache[id] == nil { cache[id] = .revoked } }
            guard let request = context.requests[id], let index = chats[request.scope.chatID],
                  let run = homeRetainedRun(id, chatIndex: index),
                  run.handoffID == nil, request.handoffDigest == nil,
                  request.projectWork == nil, request.editIntent == nil,
                  request.deviceTurn?.action == nil, run.hadComponentReview != true,
                  !request.steering.excludesHistory else { return .revoked }
            let trace = context.traces[id]
            guard trace?.restricted != true, trace?.localHistory == nil, trace?.localMemory == nil else { return .revoked }
            let result: Grant = homeTaskPaused(id) ? .paused : .active
            cache[id] = result
            return result
        }

        for (index, record) in records.enumerated() {
            guard let totals = record.totals, !totals.isEmpty else { continue }
            var checked = record
            var modified = false
            for (digest, aggregate) in totals {
                var hidden = false
                var revoked = false
                for task in aggregate.tasks {
                    let status = grant(task)
                    if status == .revoked { revoked = true; break }
                    if status == .paused { hidden = true }
                }
                if revoked {
                    modified = true
                    aggregate.withdraw(from: &checked.value)
                    checked.totals?[digest] = nil
                } else if hidden != aggregate.paused {
                    modified = true
                    checked.totals?[digest]?.paused = hidden
                }
            }
            if modified { homeAgent?.conversations[index] = checked }
        }
    }
}
