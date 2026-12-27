import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct SearchHierarchyTests {
    @Test func chatResultsOnlyAddTheMissingDistinction() {
        let area = UUID()
        let alpha = Project(name: "Alpha · Docs", areaID: area)
        let beta = Project(name: "Beta", areaID: area)
        let first = Chat(title: "Notes", role: .task, projectID: alpha.id, areaID: area)
        let second = Chat(title: "NOTES", role: .task, projectID: beta.id, areaID: area)
        let loose = Chat(title: "Notes", role: .task, areaID: area)
        let unique = Chat(title: "Draft", role: .task, projectID: beta.id, areaID: area)
        let context = ChatSearchContext(chats: [first, second, loose, unique], projects: [alpha, beta])
        #expect(context[first] == alpha.name)
        #expect(context[second] == beta.name)
        #expect(context[loose] == L10n.text("No project"))
        #expect(context[unique] == nil)
    }

    @Test func identicalProjectNamesDoNotAmbiguouslyLabelDistinctChats() {
        let area = UUID()
        let one = Project(name: "研发", areaID: area)
        let two = Project(name: "研发", areaID: area)
        let first = Chat(title: "会议笔记", role: .task, projectID: one.id, areaID: area)
        let second = Chat(title: "会议笔记", role: .task, projectID: two.id, areaID: area)
        let context = ChatSearchContext(chats: [first, second], projects: [one, two])
        #expect(context[first] != context[second])
        #expect(context[first]?.hasPrefix(one.name) == true)
    }
}

extension SearchHierarchyTests {
    @Test func searchCaptionOmitsOnlyActiveFiltersAndPreservesLocalLimit() {
        let area = Area(name: "Work", icon: .book, sortOrder: 0)
        let project = Project(name: "研发 · 记录", areaID: area.id)
        let source = WorkspaceSource(workspace: UUID(), area: area.id, project: project.id, kind: .document,
                                     id: UUID(), version: 1, fingerprint: "test", localOnly: true)
        var state = AppState()
        state.areas = [area]
        state.projects = [project]
        let result = WorkspaceSourceDetails(source, in: state, areaFilter: area.id, kindFilter: .document)
        #expect(result.kind == nil)
        #expect(result.location == project.name)
        #expect(result.localOnly)
        let preview = WorkspaceSourceDetails(source, in: state)
        #expect(preview.location == "Work › 研发 · 记录")
        #expect(preview.kind == WorkspaceSourceKind.document.lookupTitle)
        #expect(preview.kind != WorkspaceSourceKind.file.lookupTitle)
        #expect(source.lookupLabel(in: state).contains(L10n.text("Local only")))
    }

    @Test func duplicateDestinationNamesRemainRecognizableAfterAttaching() {
        let one = Chat(title: "Meeting notes", role: .task)
        let two = Chat(title: "Meeting notes", role: .task)
        let targets = [one, two]
        #expect(WorkspaceLookup.destinationTitle(one, in: [one]) == one.title)
        #expect(WorkspaceLookup.destinationTitle(one, in: targets) != WorkspaceLookup.destinationTitle(two, in: targets))
    }
}

extension SearchHierarchyTests {
    @Test func lookupFailuresRemainDistinctWithoutLeakingServiceDiagnostics() {
        #expect(WorkspaceLookupFailure(URLError(.timedOut)) == .timeout)
        #expect(WorkspaceLookupFailure(ServerError.response(status: 504, message: "private")) == .timeout)
        #expect(WorkspaceLookupFailure(ServerError.response(status: 409, message: "private")) == .changed)
        let denied = WorkspaceLookupFailure(ServerError.response(status: 403, message: "private"))
        #expect(denied == .unavailable)
        #expect(!denied.explanation.contains("private"))
        #expect(denied.explanation != L10n.text("No matching sources."))
    }
}
