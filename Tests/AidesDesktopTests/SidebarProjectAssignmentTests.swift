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

    @Test func matchingAreaPrefixesDoNotCollapseIdenticalNames() throws {
        let first = Area(id: try #require(UUID(uuidString: "12345678-0000-0000-0000-000000000001")),
                         name: "Coding", icon: .folder, sortOrder: 0)
        let other = Area(id: try #require(UUID(uuidString: "12345678-0000-0000-0000-000000000002")),
                         name: "Coding", icon: .folder, sortOrder: 1)
        let all = [first, other]
        #expect(SidebarName.area(first, in: all) != SidebarName.area(other, in: all))
        #expect(SidebarName.area(first, in: [first]) == first.name)
    }

    @Test func duplicateNamesNeedDisambiguationButUniqueNamesDoNot() {
        let project = Project(name: "Lab"), twin = Project(name: "Lab")
        #expect(SidebarName.project(project, in: [project]) == "Lab")
        let both = [project, twin]
        #expect(SidebarName.project(project, in: both) != SidebarName.project(twin, in: both))
    }
}
