import AidesCore
import Foundation

enum WorkspaceLocation: Hashable {
    case home
    case area(UUID)

    var areaID: UUID? {
        guard case let .area(id) = self else { return nil }
        return id
    }
}

struct DraftChatLocation: Hashable {
    let location: WorkspaceLocation
    let projectID: UUID?

    static let home = Self(location: .home, projectID: nil)

    func makeChat() -> Chat {
        Chat(title: "", role: .task, projectID: projectID, areaID: location.areaID)
    }
}

enum WorkspacePage: Equatable {
    case homeAgent
    case dashboard
    case component(String)
    case chat(UUID)
    case areaSettings
    case compose(DraftChatLocation)

    var chatID: UUID? {
        guard case let .chat(id) = self else { return nil }
        return id
    }
}

struct WorkspaceNavigation {
    private(set) var location = WorkspaceLocation.home
    private(set) var page: WorkspacePage?
    private var lastPage = [WorkspaceLocation: WorkspacePage]()
    private var offeredHome = false
    var collapsedProjects = Set<UUID>()
    var collapsedPages = Set<UUID>()

    func offersHome(supported: Bool, reconnecting: Bool) -> Bool {
        supported || (offeredHome && reconnecting)
    }

    /// Explicit Home presses differ from restoring a location during keyboard
    /// navigation. The latter still remembers ordinary chats and composers.
    mutating func openHome() {
        navigate(to: .home)
        show(.homeAgent)
    }

    mutating func navigate(to next: WorkspaceLocation) {
        if next == location {
            if next != .home { show(.dashboard) }
            return
        }
        location = next
        page = lastPage[next] ?? (next == .home ? nil : .dashboard)
    }

    mutating func show(_ page: WorkspacePage) {
        switch page {
        case let .compose(destination): guard destination.location == location else { return }
        case .chat: break
        case .homeAgent:
            guard location == .home else { return }
            offeredHome = true
        default: guard location != .home else { return }
        }
        lastPage[location] = page
        self.page = page
    }

    mutating func reconcilePages(_ ids: Set<String>, in area: UUID) {
        guard location == .area(area), case let .component(id) = page, !ids.contains(id) else { return }
        show(.dashboard)
    }

    mutating func cyclePage(_ delta: Int, pages: [String]) {
        let targets: [WorkspacePage] = [.dashboard] + pages.map(WorkspacePage.component)
        let index = targets.firstIndex { $0 == page } ?? 0
        show(targets[(index + delta + targets.count) % targets.count])
    }

    mutating func reconcile(areas: [Area], projects: [Project], chats: [Chat]) {
        let available = Set(areas.map(\.id))
        let projectIDs = Set(projects.map(\.id))
        collapsedProjects.formIntersection(projectIDs)
        collapsedPages.formIntersection(available)
        lastPage = lastPage.filter { place, target in
            if let id = place.areaID, !available.contains(id) { return false }
            if case let .compose(destination) = target, let projectID = destination.projectID {
                return projects.contains { $0.id == projectID && $0.areaID == place.areaID }
            }
            if let id = target.chatID {
                return chats.contains { $0.id == id && place.contains($0, projectIDs: projectIDs) }
            }
            return true
        }
        if let id = location.areaID, !available.contains(id) { location = .home }
        page = lastPage[location] ?? (location == .home ? nil : .dashboard)
    }
}

extension HomeAgentItem {
    /// Only an explicitly identified page approval opens a component review.
    /// A missing chat or task must never redirect to a different request.
    func isComponentReview(in state: AppState, now: Date) -> Bool {
        guard kind == .approval, chatID == nil, taskID == nil, receiptID != nil, pageID != nil,
              let expiresAt, expiresAt > now, let areaID, state.areas.contains(where: { $0.id == areaID })
        else { return false }
        guard let projectID else { return true }
        return state.projects.contains { $0.id == projectID && $0.areaID == areaID }
    }
}

extension WorkspaceLocation {
    func contains(_ chat: Chat, projectIDs: Set<UUID>) -> Bool {
        guard chat.archivedAt == nil else { return false }
        if case .home = self {
            return chat.areaID == nil && chat.projectID.map(projectIDs.contains) != true
        }
        return chat.areaID == areaID
    }
}
