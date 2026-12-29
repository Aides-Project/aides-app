import AidesCore
import Foundation
import Vapor

private extension HomeOverviewQuery {
    // The correction editor can repeat only a literal title and/or a single
    // state. Dropping another predicate would broaden the user's request.
    var repeatableSearch: Bool {
        focus == .progress && !conflictingDeviceRoles && !countOnly && !distribution &&
            !recent && !replyCheck && expectedPopulation == nil && !retryAdvice &&
            !compare && !refresh && !wantsPriority && relation == nil && attentionQuery == nil &&
            positions.isEmpty && absolutePosition == nil && positionPage == nil && !currentPage &&
            (exact ? terms.count == 1 : terms.isEmpty) &&
            (exact || !statuses.isEmpty) && statuses.count <= 1 &&
            statuses.isSubset(of: [.queued, .completed, .failed])
    }
}

/// Snapshot-local only. The version covers exactly the offered IDs and
/// names, never invisible device metadata or task authorization records.
struct HomeCorrectionDevices {
    let devices: [HomeScopeCorrection.Device]
    let version: String?

    init(in state: ServerState) {
        // Use the same visible aliases as homeTurn. Neither a revoked board
        // entry nor a collision after normalization can be used as a choice.
        let candidates = state.app.devices.compactMap { row -> HomeScopeCorrection.Device? in
            guard (try? state.requirePairedDevice(row.id)) != nil, let name = state.homeOverviewDeviceName(row.id),
                  !HomeOverviewQuery.key(name).isEmpty else { return nil }
            return .init(id: row.id, name: name)
        }
        let byName = Dictionary(grouping: candidates) { HomeOverviewQuery.key($0.name) }
        let unique = candidates.filter { byName[HomeOverviewQuery.key($0.name)]?.count == 1 }
        devices = unique
        version = unique.isEmpty ? nil : (try? TaskBasis.fingerprint(unique))
    }
}

extension ServerState {
    /// Called only for a conversation that passed the ordinary live history
    /// and source checks. Pending questions never authorize a task lookup.
    func homeScopeCorrection(_ record: HomeAgentLedger.Conversation, caller: UUID,
                             choices: inout HomeCorrectionDevices?) -> HomeScopeCorrection? {
        let conversation = record.value
        guard record.owner == caller, !conversation.archived, conversation.itemID == nil,
              conversation.itemVersion == nil else { return nil }
        if let pending = record.pendingOrigin {
            // Neither role has been selected for the proposed device.
            // Display the last confirmed filters, never guess a new one.
            guard record.pendingLookup == nil, let awaiting = pending.awaitingRole,
                  awaiting.turn == conversation.turns.indices.last,
                  !pending.cursor.exceptions, !pending.scope.partial,
                  let source = originalHomeSearch(pending.cursor, in: conversation, device: caller),
                  source.repeatableSearch, source.exclusion == nil, !source.exact,
                  source.intersectingTarget == nil, source.deviceRole == .origin,
                  let origin = source.resolveDevice(in: self, caller: caller),
                  let target = source.assignedTarget,
                  let name = homeOverviewDeviceName(awaiting.id),
                  let answer = homeDeviceAnswer(HomeListIntent(conversation.turns[awaiting.turn].question),
                                                caller: caller, resolvingRole: true),
                  case .named(let key) = answer, HomeOverviewQuery.key(name) == key else { return nil }
            if choices == nil { choices = HomeCorrectionDevices(in: self) }
            guard let choices, let version = choices.version,
                  Set([awaiting.id, origin, target]).isSubset(of: Set(choices.devices.map(\.id))) else { return nil }
            var edit = HomeScopeCorrection.Edit(revision: app.revision, turn: awaiting.turn,
                                                origin: .device(origin), target: .device(target))
            edit.devicesVersion = version
            return HomeScopeCorrection(title: nil, statuses: Array(source.statuses),
                                       devices: choices.devices, initial: edit)
        }
        guard let index = record.pendingLookup, conversation.turns.indices.contains(index),
              conversation.turns.count - index >= 2 else { return nil }

        let requested = homeTurn(conversation.turns[index].question, initial: index == 0)
        guard requested.operation == .progress, requested.writing == .none,
              let missing = homeMissingDevice(in: requested, caller: caller),
              missing.role == .origin || missing.role == .target,
              missing.matches(record.pendingRestrictions, in: self, caller: caller),
              missing.base.deviceRole == nil, missing.base.assignedTarget == nil,
              missing.base.repeatableSearch, !requested.request.language.inclusiveScope,
              requested.request.language.states == missing.base.statuses,
              requested.request.subject.label == missing.base.terms.first else { return nil }

        let title = missing.base.terms.first
        if let title {
            guard HomeOverviewTask.label(title) == title, !title.contains("」"), !title.contains("”") else { return nil }
        }
        if choices == nil { choices = HomeCorrectionDevices(in: self) }
        guard let choices, let version = choices.version else { return nil }
        var initial = HomeScopeCorrection.Edit(revision: app.revision, turn: conversation.turns.count - 1,
            origin: missing.role == .origin ? .pending : .unrestricted,
            target: missing.role == .target ? .pending : .unrestricted)
        initial.devicesVersion = version
        return HomeScopeCorrection(title: title, statuses: Array(missing.base.statuses),
                                   devices: choices.devices, initial: initial)
    }

    /// Execute entirely in the existing Home write transaction. The original
    /// ask path revalidates the selected rows and records exactly one turn.
    mutating func applyScopeCorrection(_ action: HomeAgentAction, device: UUID, now: Date) throws {
        guard action.action == .ask, let id = action.conversationID, let edit = action.scopeEdit,
              action.question == nil, action.itemID == nil, action.version == nil, action.task == nil,
              action.settings == nil, action.until == nil else { throw Abort(.badRequest) }
        try Task.checkCancellation()
        let current = max(now, .now)
        guard action.workspaceID == workspaceID, edit.revision == app.revision, edit.devicesVersion != nil,
              let offered = try homeSnapshot(for: device, now: current, conversationID: id).scopeCorrections?[id],
              let question = offered.question(for: edit, chinese: action.language?.lowercased().hasPrefix("zh") == true)
        else { throw Abort(.conflict) }

        var ask = HomeAgentAction(workspaceID: action.workspaceID, action: .ask)
        ask.conversationID = id
        ask.question = question
        ask.scopeEdit = edit
        ask.language = action.language
        let plan = try HomeReplyPlan(ask, in: self, device: device, now: current)
        guard offered.verifies(plan, for: edit, in: self) else { throw Abort(.conflict) }
        try Task.checkCancellation()
        try plan.save(plan.answer(interpretation: nil).text, in: &self, now: max(current, .now))
    }
}

private extension HomeScopeCorrection {
    func verifies(_ plan: HomeReplyPlan, for edit: Edit, in state: ServerState) -> Bool {
        let query = plan.requested.query
        let page = plan.page
        guard plan.requested.operation == .progress, plan.writing == .none, !plan.supportsGeneration,
              plan.conversation.turns.count - 1 == edit.turn, query.repeatableSearch,
              query.statuses == Set(statuses), query.terms == (title.map { [$0] } ?? []),
              query.exact == (title != nil), plan.requested.request.subject.label == title,
              page.focus == .progress, page.totalMatches != nil, page.scope != nil,
              page.issue == nil || page.issue == .ambiguous, !page.unresolvedDevice,
              page.pendingLookup == nil, page.pendingOrigin == nil, page.originFilter == nil,
              page.statusFilter == nil, !page.continuation, !page.countOnly, !page.needsExternalReceipt,
              page.status == statuses.first, page.namedLookup == query.exact else { return false }

        func deviceID(_ choice: Choice) -> UUID? {
            if case .device(let id) = choice { return id }
            return nil
        }
        let origin = deviceID(edit.origin)
        let target = deviceID(edit.target)
        let role: HomeOverviewQuery.DeviceRole? = origin != nil ? .origin : (target != nil ? .target : nil)
        let selected = query.resolveDevice(in: state, caller: plan.device)
        return query.deviceRole == role && page.deviceRole == role && selected == (origin ?? target) &&
            query.assignedTarget == target && page.restrictions == HomeSearchRestrictions(query: query, selected: selected)
    }
}
