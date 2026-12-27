import AidesCore
import Foundation

@MainActor extension ServerClient {
    func editResults(_ run: UUID) async throws -> ProjectEditResults {
        let results: ProjectEditResults = try await get(["tasks", run.uuidString, "edit-results"])
        guard results.run == run, results.revision > 0, Set(results.files.map(\.id)).count == results.files.count,
              Set(results.reviews.map(\.id)).count == results.reviews.count else { throw ServerError.invalidResponse }
        try results.validateDirectoryEdits()
        for file in results.files {
            _ = try ProjectRelativePath(file.name)
            if let destination = file.destination { _ = try ProjectRelativePath(destination) }
            guard (file.kind == .move) == (file.destination != nil),
                  [file.added, file.removed].compactMap({ $0 }).allSatisfy({ (0...ProjectEditBudget.hardFileBytes).contains($0) }),
                  !file.canUndo || (file.status == .verified && !file.undone),
                  !file.canRedo || (file.status == .verified && file.undone)
            else { throw ServerError.invalidResponse }
        }
        for review in results.reviews {
            let rows = results.files.filter { $0.operation == review.id && $0.status == .pending && $0.action == review.action }
            guard !rows.isEmpty, rows.count == review.selected.count, Set(rows.map(\.id)) == Set(review.selected)
            else { throw ServerError.invalidResponse }
        }
        return results
    }

    func editPage(_ results: ProjectEditResults, file: UUID, offset: Int) async throws -> ProjectEditPage {
        try await get(["tasks", results.run.uuidString, "edit-results", String(results.revision),
                       file.uuidString, String(offset)])
    }
}

/// Recompute against the live state after each suspension. No paths or
/// recovered bytes are part of the key or persisted to the conversation.
struct EditReadScope: Hashable {
    let session: ChatSession
    let workspaceID: UUID
    let run: UUID
    let chat: UUID
    let origin: UUID
    let project: UUID
    let area: UUID
    let archived: Bool
    let awaiting: Bool
    let turn: ChatTurnIdentity?

    @MainActor init?(_ workspace: Workspace, run: UUID, turn: ChatTurnIdentity? = nil) {
        guard ChatPresentationMode.enabled, !workspace.isPreview,
              let session = ChatSession(workspace), let workspaceID = workspace.currentWorkspaceID,
              let task = workspace.state.tasks.first(where: { $0.id == run && $0.isChatReply }),
              let awaiting = task.projectEditReview, let origin = task.inputMessageID,
              let chat = workspace.state.chats.first(where: { $0.id == task.chatID }),
              let area = chat.areaID, let project = chat.projectID,
              workspace.state.projects.contains(where: { $0.id == project && $0.areaID == area }),
              chat.messages.contains(where: { $0.id == origin && $0.isUser && $0.privateReplyExpiry == nil && $0.handoff == nil }),
              !chat.messages.contains(where: { $0.id == run && ($0.privateReplyExpiry != nil || $0.handoff != nil) })
        else { return nil }
        if let turn {
            guard task.status == .completed, turn.workspaceID == workspaceID, turn.chatID == chat.id,
                  turn.areaID == area, turn.projectID == project, turn.originMessageID == origin,
                  turn.taskID == run,
                  chat.messages.contains(where: { $0.id == run && $0.role == .assistant && $0.turnIdentity == turn })
            else { return nil }
        }
        self.session = session
        self.workspaceID = workspaceID
        self.run = run
        self.chat = chat.id
        self.origin = origin
        self.project = project
        self.area = area
        archived = chat.archivedAt != nil
        self.awaiting = awaiting && task.status == .waiting
        self.turn = turn
    }

    func matches(_ results: ProjectEditResults) -> Bool {
        run == results.run && chat == results.chat && project == results.project && area == results.area
    }
}

@MainActor func editResultsCurrent(_ workspace: Workspace, _ results: ProjectEditResults) -> Bool {
    guard let scope = EditReadScope(workspace, run: results.run), !scope.archived else { return false }
    return scope.matches(results)
}
