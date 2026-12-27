import AidesCore
import SwiftUI

/// Attach host results just before the final files and references. There is
/// no reserved marker that a message author could forge or duplicate.
struct ChatReplyResultSlot: View {
    let workspace: Workspace
    let chat: Chat
    let message: Message
    let progress: ReplyProgressView?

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
