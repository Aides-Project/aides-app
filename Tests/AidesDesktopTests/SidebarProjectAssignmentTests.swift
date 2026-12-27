import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct SidebarProjectAssignmentTests {
    @Test func preventSilentAssignmentOfNewChatsOrToRenamedAreas() throws {
        let workspace = Workspace(preview: true)
        let target = Area(name: "Coding", icon: .folder, sortOrder: 0)
        let project = Project(name: "Sample")
        workspace.state.areas = [target]
        workspace.state.projects = [project]
        workspace.state.chats = []
        let request = try #require(SidebarProjectAssignment(project: project, area: target.id, workspace: workspace))
        #expect(request.current(in: workspace))
        #expect(request.areaName == target.name && request.projectName == project.name)
        workspace.state.chats.append(Chat(title: "New", role: .task, projectID: project.id))
        #expect(!request.current(in: workspace))
        workspace.state.chats.removeAll()
        workspace.state.areas[0].name = "Different"
        #expect(!request.current(in: workspace))
        workspace.state.areas = [target]
        workspace.state.projects[0].areaID = target.id
        #expect(!request.current(in: workspace))
        workspace.state.projects = [project]
        workspace.deviceID = UUID()
        #expect(!request.current(in: workspace))
    }

    @Test func duplicateNamesNeedDisambiguationButUniqueNamesDoNot() {
        let project = Project(name: "Lab"), twin = Project(name: "Lab")
        #expect(SidebarProjectAssignment.label(project, in: [project]) == "Lab")
        let both = [project, twin]
        #expect(SidebarProjectAssignment.label(project, in: both) != SidebarProjectAssignment.label(twin, in: both))
    }
}
