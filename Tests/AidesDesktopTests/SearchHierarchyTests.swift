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
