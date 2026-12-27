import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ProjectFolderAccessTests {
    @Test func allExecutionModesDescribeTheirBoundaryInEitherLanguage() {
        let labels = ProjectPlatform.allCases.map { $0.label.key }
        #expect(Set(labels).count == 3)
        for label in labels {
            let translated = L10n.lookup(label, language: .simplifiedChinese)
            #expect(!label.contains(" · ") && !translated.contains(" · ") && translated != label)
        }
        #expect(L10n.lookup(ProjectPlatform.untrustedMac.label.key, language: .simplifiedChinese).contains("禁止执行"))
        #expect(ProjectPlatform.trustedMac.label.key.contains("isolated process"))
        #expect(ProjectPlatform.linux.label.key.contains("isolated virtual machine"))
    }

    @Test func staleRemovalCannotDriftToAnotherBindingOrWorkspace() throws {
        let workspace = Workspace(preview: true)
        let area = Area(name: "Work", icon: .folder, sortOrder: 0)
        var project = Project(name: "同名", areaID: area.id)
        project.checkBinding = CheckBinding(id: UUID(), platform: .trustedMac, canReport: true)
        workspace.state.areas = [area]
        workspace.state.projects = [project, Project(name: project.name, areaID: area.id)]
        let request = try #require(ProjectFolderRemoval(project.id, in: workspace))
        #expect(request.current(in: workspace) && request.projectName != project.name)
        workspace.state.projects[0].checkBinding = CheckBinding(id: UUID(), platform: .trustedMac, canReport: true)
        #expect(!request.current(in: workspace))
        workspace.state.projects[0].checkBinding = nil
        #expect(ProjectFolderRemoval(project.id, in: workspace) == nil)
        workspace.state.projects[0] = project
        #expect(request.current(in: workspace))
        workspace.state.areas[0].name = "Other"
        #expect(!request.current(in: workspace))
        workspace.state.areas[0] = area
        workspace.deviceID = UUID()
        #expect(!request.current(in: workspace))
    }

    @Test func remotePermissionChangesRequireSelectionAndReviewAgain() throws {
        let client = UUID(), project = UUID(), host = UUID(), area = UUID()
        var draft = ProjectCheckDraft(previous: UUID())
        draft.changePlatform(.trustedMac)
        for reports in [false, true] {
            let scope = ResourceScope(target: host, project: project, area: area, previous: draft.previous,
                                      platform: .trustedMac, canReport: reports)
            let row = scope.fields.updating("requester", .string(client.uuidString))
                .updating("id", .string(UUID().uuidString)).updating("name", .string("Synthetic"))
                .updating("status", .string("ready"))
            draft.choose(try ReadyResource(row, scope: scope, requester: client))
            #expect(!draft.needsNewSelection && !draft.permitsSelection)
            draft.trusted = true
            #expect(draft.permitsSelection && draft.selected?.scope == scope)
            if reports { draft.changePlatform(.linux) }
            else { draft.report(true) }
            #expect(draft.needsNewSelection && draft.selected == nil && !draft.trusted)
        }
    }
}
