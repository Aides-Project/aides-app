import Foundation

/// A visit belongs to one presentation of Settings. Child dialogs, locale
/// changes and archived chat selection never enter this history.
struct SettingsHistory {
    enum Direction: Int { case back = -1, forward = 1 }
    enum Departure: Equatable {
        case close
        case openArea(UUID, WorkspacePage)
        case pane(SettingsPane)
        case account(AccountLocation)
        case revisit(Int)
    }

    private struct Visit: Equatable {
        let pane: SettingsPane
        var location: AccountLocation? = nil
    }

    private var visits: [Visit]
    private var position = 0
    var dirty = false
    var pending: Departure?
    var pane: SettingsPane { visits[position].pane }
    var accountLocation: AccountLocation? { visits[position].location }

    init(entry: SettingsPane) { visits = [Visit(pane: entry)] }

    /// Return to the list without adding a duplicate history entry when the
    /// current detail was opened from that list. A deep link may have no list.
    var accountsListTarget: Departure {
        let list = Visit(pane: .accounts)
        if accountLocation != nil, position > 0, visits[position - 1] == list { return .revisit(position - 1) }
        return .pane(.accounts)
    }

    func target(_ direction: Direction, available: (SettingsPane) -> Bool) -> Departure? {
        var index = position + direction.rawValue
        while visits.indices.contains(index) {
            if visits[index] != visits[position] && available(visits[index].pane) { return .revisit(index) }
            index += direction.rawValue
        }
        return nil
    }

    /// Recheck the requested destination after the alert. If the connection
    /// changed meanwhile, keep the draft and stay on the current page.
    mutating func leave(_ target: Departure, discarding: Bool = false, available: (SettingsPane) -> Bool) -> Bool {
        pending = nil
        if target == .pane(pane) && accountLocation == nil { return false }
        if let accountLocation, target == .account(accountLocation) { return false }
        if dirty && !discarding {
            pending = target
            return false
        }
        switch target {
        case .close, .openArea:
            self = SettingsHistory(entry: pane)
        case .pane(let next):
            guard available(next) else { return false }
            visits.removeSubrange((position + 1)...)
            visits.append(Visit(pane: next))
            position += 1
        case .account(let location):
            guard available(.accounts) else { return false }
            visits.removeSubrange((position + 1)...)
            visits.append(Visit(pane: .accounts, location: location))
            position += 1
        case .revisit(let index):
            guard visits.indices.contains(index), visits[index] != visits[position], available(visits[index].pane) else { return false }
            position = index
        }
        dirty = false
        return true
    }
}
