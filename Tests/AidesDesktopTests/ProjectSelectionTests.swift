import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ProjectSelectionTests {
    @Test func onlyTheChosenModelAndBindingCanUseTheSelection() throws {
        let area = UUID()
        let binding = CheckBinding(id: UUID(), platform: .trustedMac, canReport: true)
        var project = Project(name: "Synthetic", areaID: area)
        project.checkBinding = binding
        var chat = Chat(title: "Check", role: .task, projectID: project.id, areaID: area)
        chat.approval = ApprovalSetting(.delegate)
        let model = ModelProfile(name: "Local", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        let choice = ProjectSelection(modelID: model.id, projectID: project.id, areaID: area,
            binding: binding, mode: .delegate, policy: chat.approval?.version, runCheck: true, report: "check.md")
        #expect(try choice.intent(chat: chat, project: project, model: model) ==
            ProjectIntent(binding: binding.id, policy: chat.approval?.version, runCheck: true, report: "check.md"))
        let cloud = ModelProfile(id: model.id, name: "Cloud", kind: .openAI, endpoint: "", model: "fixture")
        #expect(throws: ServerError.self) { try choice.intent(chat: chat, project: project, model: cloud) }
        #expect(throws: ServerError.self) { try choice.intent(chat: chat, project: nil, model: model) }
        let stale = chat
        chat.approval = ApprovalSetting(.delegate)
        #expect(throws: ServerError.self) { try choice.intent(chat: chat, project: project, model: model) }
        project.checkBinding = CheckBinding(id: UUID(), platform: .trustedMac, canReport: true)
        #expect(throws: ServerError.self) { try choice.intent(chat: stale, project: project, model: model) }
    }

    @Test func projectNameAndModeLabelsAreBoundedAndLocalized() {
        #expect(ProjectSelection.validName(String(repeating: "a", count: 77) + ".md"))
        #expect(ProjectSelection.validName("r_2-B.md"))
        for invalid in ["-x.md", "b.md\n", "a.md.md", "../r.md", "r.md/", "报告.md", String(repeating: "a", count: 78) + ".md"] {
            #expect(!ProjectSelection.validName(invalid))
        }
        #expect(ApprovalMode.allCases.map { L10n.lookup($0.label.key, language: .english) } ==
            ["Ask for approval", "Approve for me", "Full access"])
        #expect(ApprovalMode.allCases.map { L10n.lookup($0.label.key, language: .simplifiedChinese) } ==
            ["请求批准", "代我批准", "完全访问"])
    }
}
