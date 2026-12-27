import AidesCore
import SwiftUI

/// A past denial is a shortcut to current permissions, never a queued write.
struct ProjectEditAccessPrompt: View {
    let workspace: Workspace
    let chat: Chat
    let reply: Message
    let task: RunSummary
    @ViewState private var opened: ProjectEditFolderContext?

    static func matches(_ task: RunSummary, reply: Message, chat: Chat, workspace: UUID?) -> Bool {
        guard let turn = reply.turnIdentity, turn.workspaceID == workspace,
              turn.taskID == reply.id, turn.chatID == chat.id, chat.archivedAt == nil,
              turn.projectID != nil, turn.projectID == chat.projectID, turn.areaID == chat.areaID,
              reply.role == .assistant, reply.handoff == nil, reply.privateReplyExpiry == nil,
              task.isChatReply, task.chatID == chat.id, task.status == .completed, task.id == reply.id,
              task.inputMessageID == turn.originMessageID, task.projectEditAccessNeeded == true else { return false }
        return true
    }

    var body: some View {
        if Self.matches(task, reply: reply, chat: chat, workspace: workspace.currentWorkspaceID),
           let project = workspace.project(for: chat), let area = project.areaID {
            Button(ccText("Review project file access…", "核对项目文件权限…")) {
                opened = ProjectEditFolderContext(workspace, project: project.id, area: area, chat: chat.id)
            }
            .buttonStyle(.desktopFlat)
            .disabled(ChatSession(workspace) == nil || workspace.isWorking || workspace.isPreview)
            .accessibilityIdentifier("chat-review-project-file-access")
            .sheet(item: $opened) { ProjectEditFolderSheet(workspace: workspace, context: $0) }
        }
    }
}
