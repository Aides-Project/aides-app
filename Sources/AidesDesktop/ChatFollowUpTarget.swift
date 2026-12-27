import AidesCore
import Foundation

/// Captured alongside the editor action, never looked up by the latest text.
struct ChatFollowUpTarget: Encodable, Equatable, Sendable {
    let workspaceID: UUID
    let chatID: UUID
    let taskID: UUID
    let originMessageID: UUID
    let attemptID: UUID?
    let route: ChatModelRoute

    static func active(in chat: UUID, state: AppState) -> RunSummary? {
        state.tasks.first {
            $0.isReply(in: chat) &&
                ($0.isPendingReply || (state.supportsChatFollowUps && $0.status == .waiting))
        }
    }

    init?(task: RunSummary, chat: Chat, state: AppState, workspaceID: UUID?, route: ChatModelRoute?) {
        guard let workspaceID, state.supportsChatFollowUps, chat.archivedAt == nil,
              let route, route.kind.isLocal, route.available(in: state),
              route.modelID == task.modelID, chat.modelID == task.modelID,
              let current = Self.active(in: chat.id, state: state), task.id == current.id,
              current.modelID == task.modelID, current.followUpAttemptID == task.followUpAttemptID,
              let origin = current.inputMessageID, task.inputMessageID == origin,
              chat.messages.contains(where: { $0.id == origin && $0.role == .user }) else { return nil }
        self.workspaceID = workspaceID
        chatID = chat.id
        taskID = task.id
        originMessageID = origin
        attemptID = task.followUpAttemptID
        self.route = route
    }

    func current(in state: AppState, workspace: UUID?) -> Bool {
        guard let chat = state.chats.first(where: { $0.id == chatID }),
              let task = Self.active(in: chatID, state: state) else { return false }
        return Self(task: task, chat: chat, state: state, workspaceID: workspace, route: route) == self
    }

    func request(_ key: UUID, mode: ChatFollowUpMode, text: String) -> ChatFollowUpRequest {
        ChatFollowUpRequest(workspaceID: workspaceID, chatID: chatID, taskID: taskID,
            originMessageID: originMessageID, attemptID: attemptID, requestID: key,
            mode: mode, text: text, expectedRoute: route, approveCloud: false)
    }
}

extension ChatFollowUpRequest {
    func accepted(in state: AppState, device: UUID) -> Bool {
        let id = ChatSubmission.messageID(device: device, chat: chatID, request: requestID)
        guard state.supportsChatFollowUps,
              let item = state.chatFollowUps.first(where: { $0.id == id }),
              item.chatID == chatID, item.taskID == taskID, item.originMessageID == originMessageID,
              item.attemptID == attemptID, item.mode == mode, item.sequence > 0,
              item.text.utf8.elementsEqual(text.utf8) else { return false }
        switch mode {
        case .queue:
            return item.queuedTaskID != nil && [.queued, .started, .withdrawn].contains(item.status)
        case .steer:
            return item.queuedTaskID == nil && [.received, .applied, .unapplied].contains(item.status)
        }
    }
}

extension ChatFollowUp {
    func withdrawal(in state: AppState, workspace: UUID?) -> ChatFollowUpWithdrawal? {
        guard state.supportsChatFollowUps, let workspace, mode == .queue, status == .queued,
              let queuedTaskID, state.chatFollowUps.contains(self),
              state.tasks.contains(where: { $0.isReply(in: chatID) && $0.id == queuedTaskID &&
                  $0.inputMessageID == id && $0.status == .queued }) else { return nil }
        return ChatFollowUpWithdrawal(workspaceID: workspace, chatID: chatID, taskID: taskID, id: id,
                                      queuedTaskID: queuedTaskID)
    }
}
