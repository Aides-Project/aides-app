import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ContextScopeSettingsTests {
    @Test func selectedMaterialAndProjectCheckCannotShareADraft() async throws {
        let workspace = Workspace(preview: true)
        let local = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        let area = UUID()
        var project = Project(name: "Launch", areaID: area)
        project.checkBinding = CheckBinding(id: UUID(), platform: .trustedMac, canReport: true)
        workspace.state.projects = [project]
        var chat = Chat(title: "Plans", role: .task, projectID: project.id, areaID: area)
        chat.modelID = local.id
        workspace.state.chats = [chat]
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: local))
        workspace.chatRoutesSeen[chat.id] = target.route
        let review = try #require(ProjectCheckReview(workspace: workspace, chat: chat, model: local))
        let check = try #require(review.choice(run: true, report: "weekly.md"))
        let document = TurnOption(UUID(), .reference, "Brief.pdf", "", eligible: false)
        var selection = target.initialSelection(1)
        selection.includeLocal(document)
        workspace.turnSelections[chat.id] = selection
        #expect(ProjectCheckReview(workspace: workspace, chat: chat, model: local) != nil)
        selection.useOnlyMaterial(true)
        workspace.turnSelections[chat.id] = selection
        #expect(ProjectCheckReview(workspace: workspace, chat: chat, model: local) == nil)
        // A second window still had the check sheet open when the scope changed.
        workspace.projectSelections[chat.id] = check
        #expect(workspace.selectedMaterialIssue(selection, in: chat.id, attached: true) != nil)
        #expect(workspace.selectedMaterialIssue(selection, in: UUID(), attached: false) == nil)
        #expect(await !workspace.send("Review", in: chat.id, modelID: local.id, approveCloud: false))
        #expect(workspace.projectSelections[chat.id] == check)
        #expect(ChatReviewBaseline(selection).matches(workspace.turnSelections[chat.id]))
        workspace.projectSelections[chat.id] = nil
        // Removing the final document cannot silently widen the evidence set.
        selection.remove(document.id)
        workspace.turnSelections[chat.id] = selection
        #expect(workspace.selectedMaterialIssue(selection, in: chat.id, attached: true) == nil)
        #expect(workspace.selectedMaterialIssue(selection, in: chat.id, attached: false) != nil)
        #expect(await !workspace.send("Review", in: chat.id, modelID: local.id, approveCloud: false))
        #expect(workspace.turnSelections[chat.id]?.selectedOnly == true)
        #expect(workspace.state.chats.first?.messages.isEmpty == true)
        selection.useOnlyMaterial(false)
        workspace.turnSelections[chat.id] = selection
        #expect(ProjectCheckReview(workspace: workspace, chat: chat, model: local) != nil)
        workspace.turnSelections[chat.id] = target.messageOnlySelection(1)
        #expect(ProjectCheckReview(workspace: workspace, chat: chat, model: local) == nil)
    }
}
