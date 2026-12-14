import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ApprovalMenuTests {
    @Test func explicitApprovalIsScopedToOneDraftAndDoesNotStartAnOperation() async throws {
        let workspace = Workspace(preview: true)
        let first = Chat(title: "Synthetic", role: .task)
        let other = Chat(title: "Elsewhere", role: .task)
        #expect(workspace.approvalMode(for: first) == .ask)
        await workspace.chooseApproval(.full, for: first)
        #expect(workspace.approvalMode(for: first) == .ask)
        await workspace.chooseApproval(.full, for: first, confirmed: true)
        #expect(workspace.approvalMode(for: first) == .full)
        #expect(workspace.approvalMode(for: other) == .ask)
        #expect(workspace.projectSelections.isEmpty)
        await workspace.chooseApproval(.delegate, for: first)
        #expect(workspace.approvalMode(for: first) == .delegate)
        await workspace.chooseApproval(.ask, for: first)
        #expect(workspace.draftApprovals.isEmpty)
    }

    @Test func openFormIsInvalidatedByAnotherClientsPolicyOrBindingChange() async throws {
        let workspace = Workspace(preview: true)
        let model = try #require(workspace.state.chatModels.first(where: { $0.kind == .mlx }))
        let binding = CheckBinding(id: UUID(), platform: .trustedMac, canReport: true)
        let area = UUID()
        var project = Project(name: "Fixture", areaID: area)
        project.checkBinding = binding
        workspace.state.projects.append(project)
        let chat = Chat(title: "Review", role: .task, projectID: project.id, areaID: area)
        let selection = ProjectSelection(modelID: model.id, projectID: project.id, areaID: area, binding: binding,
                                         mode: .ask, policy: nil, runCheck: true, report: nil)
        #expect(workspace.canUse(selection, for: chat, model: model))
        await workspace.chooseApproval(.delegate, for: chat)
        #expect(!workspace.canUse(selection, for: chat, model: model))
        await workspace.chooseApproval(.ask, for: chat)
        var remote = chat
        remote.approval = ApprovalSetting(.ask)
        workspace.state.chats = [remote]
        #expect(!workspace.canUse(selection, for: chat, model: model))
        workspace.state.chats = [chat]
        workspace.state.projects[0].checkBinding = nil
        #expect(!workspace.canUse(selection, for: chat, model: model))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_APPROVAL_RENDER"] != nil))
    func compactAndWideSelectorsFitInBothAppearances() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Preview", role: .task)
        for scheme in [ColorScheme.light, .dark] {
            for compact in [true, false] {
                let view = ApprovalMenu(workspace: workspace, chat: chat, model: nil, compact: compact)
                    .fixedSize()
                    .environment(\.colorScheme, scheme)
                let image = try #require(ImageRenderer(content: view).cgImage)
                #expect(image.width > 10 && image.width <= (compact ? 52 : 192))
                #expect(image.height > 8 && image.height < 44)
            }
        }
    }
}
