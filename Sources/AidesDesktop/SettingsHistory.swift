import Foundation

/// A visit belongs to one presentation of Settings. Child dialogs, locale
/// changes and archived chat selection never enter this history.
struct SettingsHistory {
    enum Direction: Int { case back = -1, forward = 1 }
    enum Departure: Equatable {
        case close
        case openArea(UUID, WorkspacePage)
        case pane(SettingsPane)
        case revisit(Int)
    }

    private var visits: [SettingsPane]
    private var position = 0
    var dirty = false
    var pending: Departure?
    var pane: SettingsPane { visits[position] }

    init(entry: SettingsPane) { visits = [entry] }

    func target(_ direction: Direction, available: (SettingsPane) -> Bool) -> Departure? {
        var index = position + direction.rawValue
        while visits.indices.contains(index) {
            if visits[index] != pane && available(visits[index]) { return .revisit(index) }
            index += direction.rawValue
        }
        return nil
    }

    /// Recheck the requested destination after the alert. If the connection
    /// changed meanwhile, keep the draft and stay on the current page.
    mutating func leave(_ target: Departure, discarding: Bool = false, available: (SettingsPane) -> Bool) -> Bool {
        pending = nil
        if target == .pane(pane) { return false }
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
            visits.append(next)
            position += 1
        case .revisit(let index):
            guard visits.indices.contains(index), visits[index] != pane, available(visits[index]) else { return false }
            position = index
        }
        dirty = false
        return true
    }
}
