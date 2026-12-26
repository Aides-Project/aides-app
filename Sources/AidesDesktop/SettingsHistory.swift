import Foundation

/// State belongs to a single presentation, never to the shared workspace.
/// Page values are stable identities. A visit remembers its own offset but
/// never stores credentials, form values or display names.
struct ManagementHistory<Page: Equatable> {
    typealias Direction = SettingsHistory.Direction
    enum Departure: Equatable {
        case close
        case page(Page)
        case revisit(Int)
    }

    private struct Visit {
        let page: Page
        var offset: CGFloat = 0
    }

    private var visits: [Visit]
    private var position = 0
    var dirty = false
    var blocked = false {
        didSet { if blocked { pending = nil } }
    }
    var pending: Departure?
    var page: Page { visits[position].page }
    var offset: CGFloat {
        get { visits[position].offset }
        set { visits[position].offset = newValue }
    }

    init(entry: Page) { visits = [Visit(page: entry)] }

    func previous(ifMatching page: Page) -> Int? {
        position > 0 && visits[position - 1].page == page ? position - 1 : nil
    }

    func target(_ direction: Direction, available: (Page) -> Bool) -> Departure? {
        guard !blocked, pending == nil else { return nil }
        var index = position + direction.rawValue
        while visits.indices.contains(index) {
            let candidate = visits[index].page
            if candidate != page && available(candidate) { return .revisit(index) }
            index += direction.rawValue
        }
        return nil
    }

    /// Revalidate even after a confirmation. A second request cannot replace
    /// the destination while a user is deciding whether to discard a draft.
    mutating func leave(_ target: Departure, discarding: Bool = false, available: (Page) -> Bool) -> Bool {
        guard !blocked, pending == nil || (discarding && pending == target) else { return false }
        pending = nil
        switch target {
        case .close: break
        case .page(let next):
            guard next != page, available(next) else { return false }
        case .revisit(let index):
            guard visits.indices.contains(index), visits[index].page != page,
                  available(visits[index].page) else { return false }
        }
        if dirty && !discarding {
            pending = target
            return false
        }
        switch target {
        case .close:
            self = Self(entry: page)
        case .page(let next):
            visits.removeSubrange((position + 1)...)
            visits.append(Visit(page: next))
            position += 1
        case .revisit(let index):
            position = index
        }
        dirty = false
        return true
    }
}

/// Preserve the existing global settings routes, including the handoff from
/// an installation to a workspace page. An account list and its details are
/// distinct visits even when their visible pane is identical.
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

    private var history: ManagementHistory<Visit>
    var dirty: Bool {
        get { history.dirty }
        set { history.dirty = newValue }
    }
    var blocked: Bool {
        get { history.blocked }
        set {
            history.blocked = newValue
            if newValue { pending = nil }
        }
    }
    var offset: CGFloat {
        get { history.offset }
        set { history.offset = newValue }
    }
    var pending: Departure? {
        didSet { if pending == nil { history.pending = nil } }
    }
    var pane: SettingsPane { history.page.pane }
    var accountLocation: AccountLocation? { history.page.location }

    init(entry: SettingsPane) { history = .init(entry: Visit(pane: entry)) }

    var accountsListTarget: Departure {
        if accountLocation != nil, let index = history.previous(ifMatching: .init(pane: .accounts)) {
            return .revisit(index)
        }
        return .pane(.accounts)
    }

    func target(_ direction: Direction, available: (SettingsPane) -> Bool) -> Departure? {
        guard case .revisit(let index) = history.target(direction, available: { available($0.pane) }) else {
            return nil
        }
        return .revisit(index)
    }

    mutating func leave(_ target: Departure, discarding: Bool = false, available: (SettingsPane) -> Bool) -> Bool {
        guard pending == nil || (discarding && pending == target) else { return false }
        let action: ManagementHistory<Visit>.Departure = switch target {
        case .close, .openArea: .close
        case .pane(let next): .page(Visit(pane: next))
        case .account(let location): .page(Visit(pane: .accounts, location: location))
        case .revisit(let index): .revisit(index)
        }
        let accepted = history.leave(action, discarding: discarding, available: { available($0.pane) })
        pending = history.pending != nil ? target : nil
        if accepted && action == .close { self = SettingsHistory(entry: pane) }
        return accepted
    }
}
