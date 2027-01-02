import AidesCore
import Foundation

/// A native menu can remain open while a different client archives or
/// replaces the selected row. Recheck the original message, never its index.
struct ChatMenuTarget {
    let chat: UUID
    let area: UUID?
    let project: UUID?
    let model: UUID?
    let isAide: Bool
    let archived: Date?
    let session: ChatSession?
    let workspace: UUID?

    @MainActor init(_ chat: Chat, in workspace: Workspace) {
        self.chat = chat.id
        area = chat.areaID
        project = chat.projectID
        model = chat.modelID
        isAide = chat.isAide
        archived = chat.archivedAt
        session = ChatSession(workspace)
        self.workspace = workspace.currentWorkspaceID
    }

    @MainActor func current(in workspace: Workspace, message: Message? = nil) -> Bool {
        guard let session, session == ChatSession(workspace), self.workspace == workspace.currentWorkspaceID,
              let live = workspace.state.chats.first(where: { $0.id == chat }),
              live.areaID == area, live.projectID == project, live.modelID == model,
              live.isAide == isAide, live.archivedAt == archived else { return false }
        guard let message else { return true }
        return message.role != .system && message.privateReplyExpiry == nil && message.handoff == nil
            && live.messages.contains(message)
    }
}
