import AidesCore
import SwiftUI

/// Attach host results just before the final files and references. There is
/// no reserved marker that a message author could forge or duplicate.
struct ChatReplyResultSlot: View {
    let workspace: Workspace
    let chat: Chat
    let message: Message
    let progress: ReplyProgressView?

    /// Only a positive host attestation on this completed reply can
    /// establish zero dispatches. An empty progress list is inconclusive.
    nonisolated static func confirmsNoSubtasks(_ task: RunSummary?, message: Message, chat: UUID, workspaceID: UUID?) -> Bool {
        guard let task, task.noSubtasksDispatched == true, task.status == .completed,
              task.isReply(in: chat), message.role == .assistant, message.id == task.id,
              message.privateReplyExpiry == nil, message.handoff == nil, let turn = message.turnIdentity,
              turn.workspaceID == workspaceID, turn.chatID == chat, turn.taskID == task.id,
              task.inputMessageID == turn.originMessageID,
              task.followUpAttemptID == nil || task.followUpAttemptID == turn.attemptID else { return false }
        return true
    }

    static func boundary(in rows: [MessageBlock]) -> Int {
        guard let last = rows.lastIndex(where: { $0.kind != "file" && $0.kind != "citation" }) else { return 0 }
        return last + 1
    }

    var body: some View {
        if ChatPresentationMode.enabled, message.role == .assistant, message.privateReplyExpiry == nil,
           message.handoff == nil, let turn = message.turnIdentity, turn.taskID == message.id,
           turn.workspaceID == workspace.currentWorkspaceID, turn.chatID == chat.id {
            if let progress {
                progress.id(turn)
            }
            if let source = workspace.state.tasks.first(where: { $0.id == turn.taskID })?.projectEditHistory {
                ChatProjectEditInquiry(workspace: workspace, turn: turn, source: source)
            } else {
                ChatProjectEditSummary(workspace: workspace, chat: chat, message: message)
            }
        }
    }
}
