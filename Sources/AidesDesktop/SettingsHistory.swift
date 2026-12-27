import AidesCore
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

    fileprivate func page(at index: Int) -> Page? {
        visits.indices.contains(index) ? visits[index].page : nil
    }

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
        case components(String?)
        case pane(SettingsPane)
        case account(AccountLocation)
        case archived(UUID)
        case model(ModelStep)
        case revisit(Int)
    }

    enum ModelStep: Hashable {
        case add
        case replace(UUID, revision: Int?)
        case catalog
    }

    struct Visit: Equatable {
        let pane: SettingsPane
        var location: AccountLocation?
        var archived: UUID?
        var model: ModelStep?

        func title(in state: AppState) -> String {
            switch model {
            case .catalog: L10n.text("Download model")
            case .add: L10n.text("Connect provider")
            case .replace(let id, _):
                state.cloudConnections?.first(where: { $0.id == id })?.method == .chatGPTSubscription
                    ? L10n.text("Sign in again") : L10n.text("Replace key")
            case nil: pane.title
            }
        }

        func isCurrent(in state: AppState, workspace: UUID?) -> Bool {
            if let location { return location.workspace == workspace }
            if let archived {
                return state.chats.contains { $0.id == archived && $0.archivedAt != nil }
            }
            if case let .replace(id, revision) = model {
                return state.cloudConnections?.contains {
                    $0.id == id && $0.credentialRevision == revision
                } == true
            }
            return true
        }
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
    var visit: Visit { history.page }
    var pane: SettingsPane { history.page.pane }
    var accountLocation: AccountLocation? { history.page.location }

    init(entry: SettingsPane) { history = .init(entry: Visit(pane: entry)) }

    /// Derive both labels from the live route. Do not store credentials, form
    /// text or user-selected names in the history or the confirmation.
    func discardMessage(in state: AppState) -> String {
        let source = visit.title(in: state)
        let destination: String? = switch pending {
        case .pane(let page): page.title
        case .revisit(let index): history.page(at: index)?.title(in: state)
        case .archived: SettingsPane.archivedChats.title
        case .account: SettingsPane.accounts.title
        case .model(let step): Visit(pane: .models, model: step).title(in: state)
        case .components: L10n.text("Components")
        case .openArea: L10n.text("Area")
        case .close, nil: nil
        }
        if destination == source {
            return ccText("Continuing in “\(source)” will discard your current edits.",
                          "继续在「\(source)」中操作将放弃当前编辑。")
        }
        if let destination {
            return ccText("You’ll leave “\(source)” without saving and open “\(destination)”.",
                          "将放弃「\(source)」中尚未保存的更改，并打开「\(destination)」。")
        }
        return ccText("Settings will close without saving changes in “\(source)”.",
                      "将关闭设置，并放弃「\(source)」中尚未保存的更改。")
    }

    var accountsListTarget: Departure { parentTarget(.accounts) }

    func parentTarget(_ parent: SettingsPane) -> Departure {
        if let index = history.previous(ifMatching: .init(pane: parent)) { return .revisit(index) }
        return .pane(parent)
    }

    /// Decisions are made for one connection lease. Keep the user's place
    /// on reconnect, but never carry a credential editor into another lease.
    mutating func invalidateLease(from previous: WorkspaceRouteLease, to next: WorkspaceRouteLease) {
        guard previous != next else { return }
        pending = nil
        if previous.reset != next.reset || visit.model != nil ||
            (previous.workspace != nil && next.workspace != nil && previous.workspace != next.workspace) ||
            (previous.device != nil && next.device != nil && previous.device != next.device) {
            self = .init(entry: pane)
        }
    }

    func target(_ direction: Direction, valid: (Visit) -> Bool = { _ in true },
                available: (SettingsPane) -> Bool) -> Departure? {
        guard case .revisit(let index) = history.target(direction, available: { available($0.pane) && valid($0) }) else {
            return nil
        }
        return .revisit(index)
    }

    mutating func leave(_ target: Departure, discarding: Bool = false,
                        valid: (Visit) -> Bool = { _ in true }, available: (SettingsPane) -> Bool) -> Bool {
        guard pending == nil || (discarding && pending == target) else { return false }
        let action: ManagementHistory<Visit>.Departure = switch target {
        case .close, .openArea, .components: .close
        case .archived(let id): .page(Visit(pane: .archivedChats, archived: id))
        case .model(let step): .page(Visit(pane: .models, model: step))
        case .pane(let next): .page(Visit(pane: next))
        case .account(let location): .page(Visit(pane: .accounts, location: location))
        case .revisit(let index): .revisit(index)
        }
        let accepted = history.leave(action, discarding: discarding, available: { available($0.pane) && valid($0) })
        pending = history.pending != nil ? target : nil
        if accepted && action == .close { self = SettingsHistory(entry: pane) }
        return accepted
    }
}
