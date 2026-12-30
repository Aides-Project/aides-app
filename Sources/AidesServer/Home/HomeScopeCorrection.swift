import AidesCore
import Foundation
import Vapor

/// Only IDs of paired devices with distinct, displayable aliases can be
/// selected. Never resolve an alias found in a question or an answer.
struct HomeCorrectionDevices {
    let devices: [HomeScopeCorrection.Device]
    let version: String?

    init(in state: ServerState) {
        let candidates = state.app.devices.compactMap { row -> HomeScopeCorrection.Device? in
            guard (try? state.requirePairedDevice(row.id)) != nil,
                  let name = state.homeOverviewDeviceName(row.id) else { return nil }
            return .init(id: row.id, name: name)
        }
        func key(_ name: String) -> String {
            name.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        }
        let grouped = Dictionary(grouping: candidates) { key($0.name) }
        let unique = candidates.filter { !key($0.name).isEmpty && grouped[key($0.name)]?.count == 1 }
        devices = unique
        version = unique.isEmpty ? nil : (try? TaskBasis.fingerprint(unique))
    }
}

extension HomeAgentLedger.Conversation {
    /// A legacy clarification without a verified list cannot start a search.
    /// For a paged list, every displayed page must still belong to the same
    /// complete host-side proof. A missing or withdrawn total ends paging.
    var editableList: HomeOverviewAnchor? {
        guard value.itemID == nil, value.itemVersion == nil, !value.archived,
              pendingLookup == nil, pendingSubset == nil, previousList == nil,
              let last = value.turns.indices.last else { return nil }
        let list: HomeOverviewAnchor
        if let pendingOrigin {
            guard pendingOrigin.awaitingRole?.turn == last else { return nil }
            list = pendingOrigin
        } else {
            guard let scope = overviewScope, let cursor = overviewCursor, cursor.page == last else { return nil }
            list = HomeOverviewAnchor(scope: scope, cursor: cursor)
        }
        let cursor = list.cursor
        guard !cursor.exceptions, cursor.restrictions?.editable == true,
              value.turns.indices.contains(cursor.search), value.turns.indices.contains(cursor.page),
              cursor.search <= cursor.page else { return nil }
        if list.scope.partial {
            guard cursor.explicitList == true, pendingOrigin == nil, pendingRestrictions == nil,
                  cursor.targetFilter == nil, cursor.originFilter == nil, cursor.statusFilter == nil,
                  let total = totals?[list.scope.digest], !total.paused,
                  total.tasks.count > HomeOverviewPage.limit else { return nil }
            var shown = 0
            for i in cursor.search...cursor.page {
                guard total.turns[i] != nil, let pins = value.turns[i].tasks,
                      !pins.isEmpty, pins.count == min(HomeOverviewPage.limit, total.tasks.count - shown),
                      pins.allSatisfy({ total.tasks.contains($0.taskID) }) else { return nil }
                shown += pins.count
            }
            guard shown == cursor.shown else { return nil }
        } else if cursor.shown != (value.turns[cursor.page].tasks?.count ?? 0) {
            return nil
        }
        return list
    }

    func hasMore(_ list: HomeOverviewAnchor) -> Bool {
        list.scope.partial && list.cursor.shown < (totals?[list.scope.digest]?.tasks.count ?? 0)
    }
}

extension ServerState {
    func homeScopeCorrection(_ record: HomeAgentLedger.Conversation, list: HomeOverviewAnchor,
                             caller: UUID, choices: inout HomeCorrectionDevices?) -> HomeScopeCorrection? {
        guard record.owner == caller, let filter = list.cursor.restrictions,
              let last = record.value.turns.indices.last else { return nil }
        if choices == nil { choices = HomeCorrectionDevices(in: self) }
        guard let choices, let version = choices.version else { return nil }
        let selected = [filter.origin, filter.assignedTarget, list.awaitingRole?.id].compactMap { $0 }
        guard Set(selected).isSubset(of: Set(choices.devices.map(\.id))) else { return nil }
        var initial = HomeScopeCorrection.Edit(revision: app.revision, turn: last,
            origin: filter.origin.map(HomeScopeCorrection.Choice.device) ?? .unrestricted,
            target: filter.assignedTarget.map(HomeScopeCorrection.Choice.device) ?? .unrestricted)
        initial.devicesVersion = version
        return HomeScopeCorrection(title: nil, statuses: filter.states, devices: choices.devices, initial: initial)
    }

    /// Rebuild the offer in this transaction. The formatted question is
    /// a display receipt only and is never parsed to decide what to read.
    mutating func applyScopeRequest(_ action: HomeAgentAction, device: UUID, now: Date) throws {
        guard action.inputPolicyVersion == AppState.currentInputPolicy else { throw Abort(.conflict) }
        try Task.checkCancellation()
        let current = max(now, .now)
        let plan = try HomeReplyPlan(action, in: self, device: device, now: current)
        guard plan.page.focus == .progress, !plan.supportsGeneration else { throw Abort(.conflict) }
        try Task.checkCancellation()
        try plan.save(plan.answer(interpretation: nil), in: &self, now: max(current, .now))
    }
}

extension HomeScopeCorrection {
    func selected(_ edit: Edit) throws -> HomeSearchRestrictions {
        guard edit.turn == initial.turn, edit.revision == initial.revision,
              edit.devicesVersion != nil, edit.devicesVersion == initial.devicesVersion,
              edit != initial, title == nil else { throw Abort(.conflict) }
        func resolve(_ choice: Choice) throws -> UUID? {
            switch choice {
            case .unrestricted: return nil
            case .device(let id):
                guard devices.contains(where: { $0.id == id }) else { throw Abort(.conflict) }
                return id
            case .pending: throw Abort(.conflict)
            }
        }
        let origin = try resolve(edit.origin), target = try resolve(edit.target)
        let role: HomeSearchRestrictions.DeviceRole? = origin != nil ? .origin : (target != nil ? .target : nil)
        return .init(states: statuses, recent: false, role: role, device: origin ?? target, assignedTarget: target)
    }
}
