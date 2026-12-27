import AidesCore
import Foundation

/// Resolve a result against the live workspace, never the title or area
/// attached to an earlier search response. The caller also rechecks its lease.
extension WorkspaceLocation {
    static func searchDestination(chat id: UUID, in state: AppState) -> Self? {
        guard let chat = state.chats.first(where: { $0.id == id }), chat.archivedAt == nil else { return nil }
        if let project = chat.projectID {
            guard let owner = state.projects.first(where: { $0.id == project }),
                  owner.areaID == chat.areaID else { return nil }
        }
        guard let area = chat.areaID else { return chat.projectID == nil ? .home : nil }
        guard state.areas.contains(where: { $0.id == area }) else { return nil }
        return .area(area)
    }
}

/// A search is already scoped to one Area. Only add a second line for
/// ambiguous titles, and use a short code only if the project cannot resolve it.
struct ChatSearchContext {
    private var details = [UUID: String]()

    init(chats: [Chat], projects: [Project]) {
        let names = Dictionary(projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let grouped = Dictionary(grouping: chats) { chatTitle($0).trimmed.lowercased() }
        for matches in grouped.values where matches.count > 1 {
            let owners = Dictionary(grouping: matches) { chat in
                chat.projectID.flatMap { names[$0] } ?? L10n.text("No project")
            }
            for (owner, items) in owners {
                for item in items {
                    details[item.id] = items.count > 1 ? "\(owner) (\(item.id.uuidString.prefix(8)))" : owner
                }
            }
        }
    }

    subscript(_ chat: Chat) -> String? { details[chat.id] }
}
