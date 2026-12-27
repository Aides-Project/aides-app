import AidesCore
import Foundation

extension ContextRequest {
    var turnIdentity: ChatTurnIdentity? {
        guard let attemptID, origin != taskID else { return nil }
        return ChatTurnIdentity(workspaceID: scope.workspaceID, areaID: scope.areaID, projectID: scope.projectID,
                                chatID: scope.chatID, originMessageID: origin, taskID: taskID, attemptID: attemptID)
    }
}

extension ServerState {
    /// commitReply saves the completion trace and assistant message in the
    /// same transaction. Never infer an attempt from a historical message.
    func completedChatTurn(_ id: UUID, chatID: UUID) -> ChatTurnIdentity? {
        guard ChatProjection.turnEnabled, let request = context.requests[id],
              request.taskID == id, request.scope.chatID == chatID, request.scope.workspaceID == workspaceID,
              request.handoffDigest == nil, context.mail[id] == nil, context.traces[id]?.completedAtRevision != nil,
              let chat = app.chats.first(where: { $0.id == chatID }),
              let scope = try? resolve(chat), request.accepts(scope) else { return nil }
        return request.turnIdentity
    }
}
