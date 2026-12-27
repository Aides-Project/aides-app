import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ProjectEditSubmissionApprovalTests {
    @Test func renderedReviewChoiceIsNotReplacedByAnIncomingDelta() {
        let workspace = Workspace(preview: true)
        var chat = Chat(title: "Review", role: .task, projectID: UUID(), areaID: UUID())
        let ask = ApprovalSetting(.ask)
        chat.approval = ask
        workspace.state.chats = [chat]
        let beforeSend = workspace.submissionApproval(for: chat)
        #expect(beforeSend.version == ask.version && beforeSend.draft == nil)
        workspace.state.chats[0].approval = ApprovalSetting(.ask, followsProjectAccess: true)
        let refreshed = workspace.submissionApproval(for: chat)
        #expect(refreshed.version == workspace.state.chats[0].approval?.version)
        #expect(refreshed != beforeSend)
        workspace.state.chats[0].approval = ApprovalSetting(.ask)
        #expect(workspace.submissionApproval(for: chat) != beforeSend)
    }

    @Test func firstMessageKeepsItsUnsavedChoiceThroughCreation() async {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "First", role: .task, projectID: UUID(), areaID: UUID())
        let inherited = workspace.submissionApproval(for: chat)
        await workspace.chooseApproval(.ask, for: chat)
        let explicit = workspace.submissionApproval(for: chat)
        #expect(inherited.version == nil && inherited.draft == nil)
        #expect(explicit.version == nil && explicit.draft == .ask)
        workspace.state.chats = [chat]
        #expect(workspace.submissionApproval(for: chat) == explicit)
        workspace.state.chats[0].approval = ApprovalSetting(.ask, followsProjectAccess: true)
        #expect(workspace.submissionApproval(for: chat) != explicit)
        #expect(workspace.approvalChoice(for: chat) == .mode(.ask))
    }
}
