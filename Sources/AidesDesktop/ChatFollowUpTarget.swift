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
    let expectedApproval: UUID?
    private let allowedModes: [ChatFollowUpMode]?
    private(set) var homeTask: HomeTaskContinuation?

    func allows(_ mode: ChatFollowUpMode) -> Bool { allowedModes?.contains(mode) != false }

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
              current.followUpModes == task.followUpModes, current.followUpModes?.isEmpty != true,
              let origin = current.inputMessageID, task.inputMessageID == origin,
              chat.messages.last(where: { $0.id == origin && $0.role == .user }) != nil else { return nil }
        self.workspaceID = workspaceID
        chatID = chat.id
        taskID = task.id
        originMessageID = origin
        attemptID = task.followUpAttemptID
        allowedModes = current.followUpModes
        self.route = route
        cloudPreferenceRevision = route.kind.isLocal ? nil : state.settings.preferenceRevision
        expectedApproval = chat.projectID == nil ? nil : chat.approval?.version
    }

    func current(in state: AppState, workspace: UUID?) -> Bool {
        guard let chat = state.chats.first(where: { $0.id == chatID }),
              let task = Self.active(in: chatID, state: state) else { return false }
        guard var candidate = Self(task: task, chat: chat, state: state, workspaceID: workspace, route: route) else { return false }
        candidate.homeTask = homeTask
        return candidate == self
    }

    @MainActor func current(in workspace: Workspace) -> Bool {
        guard current(in: workspace.state, workspace: workspace.currentWorkspaceID) else { return false }
        guard let homeTask else { return true }
        guard let session = ChatSession(workspace), session.device == homeTask.viewer,
              !workspace.home.isRechecking, let snapshot = workspace.home.snapshot,
              snapshot.settings.enabled, snapshot.workspaceID == workspaceID,
              snapshot.continuations?.contains(homeTask) == true,
              homeTask.task.chatID == chatID, homeTask.task.messageID == originMessageID,
              homeTask.task.taskID == taskID, homeTask.attemptID == attemptID,
              homeTask.task.link(in: workspace.state) != nil,
              Self.active(in: chatID, state: workspace.state)?.status == .running else { return false }
        return true
    }

    @MainActor static func fromHome(_ ref: HomeAgentTaskReference, conversation: UUID,
                                    in workspace: Workspace) -> Self? {
        let state = workspace.state
        guard let pin = workspace.home.snapshot?.continuations?.first(where: {
            $0.conversationID == conversation && $0.task == ref
        }), let task = active(in: ref.chatID, state: state), let chat = state.chats.first(where: { $0.id == ref.chatID }),
        let model = state.chatModels.first(where: { $0.id == chat.modelID }),
        let route = ChatModelRoute(model, in: state),
        workspace.chatRoutesSeen[chat.id].map({ $0 == route }) ?? true,
        var target = Self(task: task, chat: chat, state: state, workspaceID: workspace.currentWorkspaceID, route: route),
        target.allows(.steer) else { return nil }
        target.homeTask = pin
        return target.current(in: workspace) ? target : nil
    }

    func request(_ key: UUID, mode: ChatFollowUpMode, text: String,
                 review: ChatFollowUpReview? = nil) -> ChatFollowUpRequest {
        let approved = review?.matches(self, mode: mode, text: text) == true
        var request = ChatFollowUpRequest(workspaceID: workspaceID, chatID: chatID, taskID: taskID,
            originMessageID: originMessageID, attemptID: attemptID, requestID: key,
            mode: mode, text: text, expectedRoute: route, approveCloud: approved,
            cloudPreferenceRevision: approved ? cloudPreferenceRevision : nil,
            expectedApproval: mode == .queue ? expectedApproval : nil)
        request.homeTask = homeTask
        return request
    }
}

/// Survives switching chats without retaining the text or a cloud approval.
/// A transport failure is only resolved by a matching host receipt or an
/// explicit decision to discard the local attempt.
struct ChatFollowUpDelivery: Identifiable {
    private struct Fingerprint: Encodable {
        let target: ChatFollowUpTarget
        let mode: ChatFollowUpMode
        let text: String
    }

    let target: ChatFollowUpTarget
    let mode: ChatFollowUpMode
    // A receipt may be checked in a different window. Do not retain
    // the editor or identify its owner by matching the submitted text.
    weak var editor: HomeTaskDraft?
    private let attempt: ChatSubmissionAttempt
    var id: UUID { attempt.requestID }
    var device: UUID { attempt.device }

    init(target: ChatFollowUpTarget, mode: ChatFollowUpMode, text: String, device: UUID, chat: Chat) throws {
        self.target = target
        self.mode = mode
        attempt = try ChatSubmissionAttempt(workspace: target.workspaceID, device: device, chat: chat,
            body: Fingerprint(target: target, mode: mode, text: text.trimmed))
    }

    func matches(_ text: String, in chat: Chat) -> Bool {
        guard let candidate = try? Self(target: target, mode: mode, text: text, device: device, chat: chat) else {
            return false
        }
        return attempt.matches(candidate.attempt)
    }

    func confirmed(in state: AppState) -> Bool {
        let key = ChatSubmission.messageID(device: device, chat: target.chatID, request: id)
        guard let receipt = state.chatFollowUps.first(where: { $0.id == key }),
              let chat = state.chats.first(where: { $0.id == target.chatID }),
              matches(receipt.text, in: chat) else { return false }
        return target.request(id, mode: mode, text: receipt.text).accepted(in: state, device: device)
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
    let retryID: UUID?
    @MainActor private var consumed = false

    init?(target: ChatFollowUpTarget, mode: ChatFollowUpMode, text: String, session: ChatSession, retryID: UUID? = nil) {
        guard target.allows(mode), !target.route.kind.isLocal, let method = target.route.method,
              !text.trimmed.isEmpty, ModelContent.classify(text) == .ordinary else { return nil }
        self.target = target
        self.mode = mode
        self.text = text
        self.session = session
        self.retryID = retryID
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
