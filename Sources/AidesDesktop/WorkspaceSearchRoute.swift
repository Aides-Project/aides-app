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
