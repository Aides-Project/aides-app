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
    let cloudPreferenceRevision: Int?

    static func firstUnfinished(in chat: UUID, state: AppState) -> RunSummary? {
        state.tasks.first {
            $0.isReply(in: chat) &&
                ($0.isPendingReply || (state.supportsChatFollowUps && $0.status == .waiting))
        }
    }

    // An executor may still be serving a different chat. A queued child
    // has no active turn until the host transitions its own receipt.
    static func active(in chat: UUID, state: AppState) -> RunSummary? {
        guard let first = firstUnfinished(in: chat, state: state) else { return nil }
        if first.status == .queued && state.chatFollowUps.contains(where: {
            $0.chatID == chat && $0.mode == .queue && $0.status == .queued && $0.queuedTaskID == first.id
        }) { return nil }
        return first
    }

    init?(task: RunSummary, chat: Chat, state: AppState, workspaceID: UUID?, route: ChatModelRoute?) {
        guard let workspaceID, state.supportsChatFollowUps, chat.archivedAt == nil,
              let route, route.available(in: state), route.kind.isLocal || route.method != nil,
              route.modelID == task.modelID, chat.modelID == task.modelID,
              let current = Self.active(in: chat.id, state: state), task.id == current.id,
              current.modelID == task.modelID, current.followUpAttemptID == task.followUpAttemptID,
              let origin = current.inputMessageID, task.inputMessageID == origin,
              chat.messages.last(where: { $0.id == origin && $0.role == .user }) != nil else { return nil }
        self.workspaceID = workspaceID
        chatID = chat.id
        taskID = task.id
        originMessageID = origin
        attemptID = task.followUpAttemptID
        self.route = route
        cloudPreferenceRevision = route.kind.isLocal ? nil : state.settings.preferenceRevision
    }

    func current(in state: AppState, workspace: UUID?) -> Bool {
        guard let chat = state.chats.first(where: { $0.id == chatID }),
              let task = Self.active(in: chatID, state: state) else { return false }
        return Self(task: task, chat: chat, state: state, workspaceID: workspace, route: route) == self
    }

    func request(_ key: UUID, mode: ChatFollowUpMode, text: String,
                 review: ChatFollowUpReview? = nil) -> ChatFollowUpRequest {
        let approved = review?.matches(self, mode: mode, text: text) == true
        return ChatFollowUpRequest(workspaceID: workspaceID, chatID: chatID, taskID: taskID,
            originMessageID: originMessageID, attemptID: attemptID, requestID: key,
            mode: mode, text: text, expectedRoute: route, approveCloud: approved,
            cloudPreferenceRevision: approved ? cloudPreferenceRevision : nil)
    }
}

/// Only the active sheet holds the text. Editing it, switching modes or
/// changing the route or preference revision invalidates the review.
final class ChatFollowUpReview: Identifiable {
    let id = UUID()
    let target: ChatFollowUpTarget
    let mode: ChatFollowUpMode
    let text: String
    let recipient: String
    let session: ChatSession
    @MainActor private var consumed = false

    init?(target: ChatFollowUpTarget, mode: ChatFollowUpMode, text: String, session: ChatSession) {
        guard !target.route.kind.isLocal, let method = target.route.method,
              !text.trimmed.isEmpty, ModelContent.classify(text) == .ordinary else { return nil }
        self.target = target
        self.mode = mode
        self.text = text
        self.session = session
        recipient = method.provider.name + " · " + target.route.model
    }

    func matches(_ target: ChatFollowUpTarget, mode: ChatFollowUpMode, text: String) -> Bool {
        target == self.target && self.mode == mode && self.text.utf8.elementsEqual(text.utf8)
    }

    @MainActor func consume(for target: ChatFollowUpTarget, mode: ChatFollowUpMode,
                            text: String, session: ChatSession?) -> Bool {
        guard !consumed, self.session == session, matches(target, mode: mode, text: text) else { return false }
        consumed = true
        return true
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
