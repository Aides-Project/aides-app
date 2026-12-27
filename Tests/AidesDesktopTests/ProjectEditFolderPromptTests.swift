import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ProjectEditFolderPromptTests {
    @Test func hostDenialIsSpecificToTheActualTurn() throws {
        let workspace = UUID(), origin = UUID()
        var chat = Chat(title: "Report", role: .project, projectID: UUID(), areaID: UUID())
        var reply = Message("Review project file access", role: .assistant)
        var task = RunSummary(title: "Test", chatID: chat.id, id: reply.id, inputMessageID: origin)
        task.status = .completed
        func prompt() -> Bool {
            ProjectEditAccessPrompt.matches(task, reply: reply, chat: chat, workspace: workspace)
        }
        #expect(!prompt())
        reply.turnIdentity = .init(workspaceID: workspace, areaID: chat.areaID, projectID: chat.projectID,
                                   chatID: chat.id, originMessageID: origin, taskID: reply.id, attemptID: UUID())
        #expect(!prompt())
        task.projectEditAccessNeeded = true
        #expect(prompt())
        #expect(!ProjectEditAccessPrompt.matches(task, reply: reply, chat: chat, workspace: UUID()))
        #expect(!ProjectEditAccessPrompt.matches(task, reply: reply.displaying("private", until: .distantFuture),
                                                chat: chat, workspace: workspace))
        task.status = .running
        #expect(!prompt())
        task.status = .completed
        chat.archivedAt = .now
        #expect(!prompt())
    }
}
