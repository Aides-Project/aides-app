import AidesCore
import Testing
@testable import AidesDesktop

@Test func areaPagesReplaceEachOtherAndHomeKeepsItsChat() {
    let first = Area(name: "First", icon: .folder, sortOrder: 0)
    let second = Area(name: "Second", icon: .star, sortOrder: 1)
    let homeChat = Chat(title: "Home", role: .task)
    let areaChat = Chat(title: "First chat", role: .task, areaID: first.id)
    var navigation = WorkspaceNavigation()

    navigation.show(.chat(homeChat.id))
    navigation.navigate(to: .area(first.id))
    #expect(navigation.page == .dashboard)
    navigation.show(.chat(areaChat.id))
    #expect(navigation.page == .chat(areaChat.id))
    navigation.show(.areaSettings)
    #expect(navigation.page == .areaSettings)
    navigation.navigate(to: .area(first.id))
    #expect(navigation.page == .dashboard)

    navigation.navigate(to: .area(second.id))
    #expect(navigation.page == .dashboard)
    navigation.navigate(to: .home)
    #expect(navigation.page == .chat(homeChat.id))
    navigation.navigate(to: .area(first.id))
    #expect(navigation.page == .dashboard)
}

@Test func reconciliationReturnsToDashboardAfterMembershipChanges() {
    let first = Area(name: "First", icon: .folder, sortOrder: 0)
    let second = Area(name: "Second", icon: .star, sortOrder: 1)
    var project = Project(name: "Existing project", areaID: first.id)
    var chat = Chat(title: "Project chat", role: .task, projectID: project.id, areaID: first.id)
    var navigation = WorkspaceNavigation()
    navigation.navigate(to: .area(first.id))
    navigation.show(.chat(chat.id))

    project.areaID = second.id
    chat.areaID = second.id
    navigation.reconcile(areas: [first, second], projects: [project], chats: [chat])
    #expect(navigation.page == .dashboard)
    #expect(!WorkspaceLocation.home.contains(chat, projectIDs: [project.id]))
    #expect(WorkspaceLocation.area(second.id).contains(chat, projectIDs: [project.id]))

    chat.areaID = nil
    #expect(!WorkspaceLocation.home.contains(chat, projectIDs: [project.id]))
    #expect(WorkspaceLocation.home.contains(chat, projectIDs: []))
}

@Test func archivedChatLeavesWorkspaceNavigation() {
    let area = Area(name: "Coding", icon: .hammer, sortOrder: 0)
    let project = Project(name: "Client", areaID: area.id)
    var chat = Chat(title: "Archived fixture", role: .task, projectID: project.id, areaID: area.id)
    var navigation = WorkspaceNavigation()
    navigation.navigate(to: .area(area.id))
    navigation.show(.chat(chat.id))
    navigation.reconcile(areas: [area], projects: [project], chats: [chat])
    #expect(navigation.page == .chat(chat.id))

    chat.archivedAt = .now
    navigation.reconcile(areas: [area], projects: [project], chats: [chat])
    #expect(navigation.page == .dashboard)
    #expect(!WorkspaceLocation.area(area.id).contains(chat, projectIDs: [project.id]))
}

@Test func restoreOnlyLivePagesAndChatsInTheirOwnArea() {
    let first = Area(name: "First", icon: .book, sortOrder: 0)
    let second = Area(name: "Second", icon: .chart, sortOrder: 1)
    var navigation = WorkspaceNavigation()
    var chat = Chat(title: "First only", role: .task, areaID: first.id)
    navigation.navigate(to: .area(first.id))
    navigation.show(.chat(chat.id))
    navigation.navigate(to: .area(second.id))
    navigation.show(.component("ledger"))
    navigation.navigate(to: .area(first.id))
    #expect(navigation.page == .chat(chat.id))
    navigation.navigate(to: .area(second.id))
    navigation.reconcilePages([], in: first.id)
    #expect(navigation.page == .component("ledger"))
    navigation.reconcilePages([], in: second.id)
    #expect(navigation.page == .dashboard)
    chat.archivedAt = .now
    navigation.reconcile(areas: [first, second], projects: [], chats: [chat])
    navigation.navigate(to: .area(first.id))
    #expect(navigation.page == .dashboard)
    navigation.navigate(to: .home)
    navigation.show(.component("ledger"))
    #expect(navigation.page == nil)
}

@Test func pageShortcutsWrapBetweenDashboardAndTheCurrentAreaPages() {
    let area = Area(name: "Field notes", icon: .book, sortOrder: 0)
    let pages = ["read", "write"]
    var navigation = WorkspaceNavigation()
    navigation.navigate(to: .area(area.id))
    for page in [WorkspacePage.component("read"), .component("write"), .dashboard] {
        navigation.cyclePage(1, pages: pages)
        #expect(navigation.page == page)
    }
    navigation.cyclePage(-1, pages: pages)
    #expect(navigation.page == .component("write"))
    navigation.reconcilePages([], in: area.id)
    for delta in [-1, 1] {
        navigation.cyclePage(delta, pages: [])
        #expect(navigation.page == .dashboard)
    }
    navigation.openHome()
    navigation.cyclePage(1, pages: pages)
    #expect(navigation.page == .homeAgent)
}
