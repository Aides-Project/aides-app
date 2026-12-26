import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct WorkspaceSearchRouteTests {
    @Test func resolvesLiveOwnerAndRejectsArchivedOrMissingReferences() {
        var state = AppState()
        let area = Area(name: "Work", icon: .book, sortOrder: 0)
        var project = Project(name: "Work", areaID: area.id)
        let local = Chat(title: "Notes", role: .task)
        let grouped = Chat(title: "Notes", role: .task, projectID: project.id, areaID: area.id)
        let direct = Chat(title: "Notes", role: .task, areaID: area.id)
        state.areas = [area]
        state.chats = [local, grouped, direct]
        #expect(WorkspaceLocation.searchDestination(chat: local.id, in: state) == .home)
        #expect(WorkspaceLocation.searchDestination(chat: grouped.id, in: state) == nil)
        #expect(WorkspaceLocation.searchDestination(chat: direct.id, in: state) == .area(area.id))
        state.projects = [project]
        #expect(WorkspaceLocation.searchDestination(chat: grouped.id, in: state) == .area(area.id))
        project.areaID = UUID()
        state.projects = [project]
        #expect(WorkspaceLocation.searchDestination(chat: grouped.id, in: state) == nil)
        state.chats[0].archivedAt = .now
        state.areas.removeAll()
        #expect(WorkspaceLocation.searchDestination(chat: local.id, in: state) == nil)
        #expect(WorkspaceLocation.searchDestination(chat: direct.id, in: state) == nil)
        #expect(WorkspaceLocation.searchDestination(chat: UUID(), in: state) == nil)
    }
}
