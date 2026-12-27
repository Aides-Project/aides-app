import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct HomeAgentDesktopTests {
    @Test func homeButtonAlwaysReturnsToOverviewWithoutMakingAChat() {
        let homeChat = Chat(title: "Choose a draft", role: .task)
        let area = Area(name: "Design", icon: .paintbrush, sortOrder: 0)
        var navigation = WorkspaceNavigation()
        navigation.openHome()
        navigation.reconcile(areas: [], projects: [], chats: [])
        #expect(navigation.location == .home)
        #expect(navigation.page == .homeAgent)
        #expect(navigation.page?.chatID == nil)

        navigation.show(.chat(homeChat.id))
        navigation.openHome()
        navigation.reconcile(areas: [area], projects: [], chats: [homeChat])
        #expect(navigation.page == .homeAgent)
        navigation.show(.compose(.home))
        navigation.navigate(to: .area(area.id))
        navigation.show(.homeAgent)
        #expect(navigation.page == .dashboard)
        navigation.openHome()
        #expect(navigation.page == .homeAgent)
        navigation.show(.compose(.home))
        navigation.reconcile(areas: [area], projects: [], chats: [homeChat])
        #expect(navigation.page == .compose(.home))
        navigation.show(.chat(homeChat.id))
        #expect(navigation.page?.chatID == homeChat.id)
    }

    @Test func overviewStaysSeparateFromAreaPagesAndArchivedChats() {
        var navigation = WorkspaceNavigation()
        var archived = Chat(title: "Old notes", role: .task)
        archived.archivedAt = .now
        navigation.openHome()
        navigation.show(.activity)
        navigation.show(.areaSettings)
        navigation.show(.dashboard)
        navigation.show(.component("calendar"))
        navigation.reconcile(areas: [], projects: [], chats: [archived])
        #expect(navigation.page == .homeAgent)
        #expect(!WorkspaceLocation.home.contains(archived, projectIDs: []))
    }

    @Test func settingsAreWorkspaceBoundAndSearchableInBothLanguages() {
        #expect(SettingsPane.homeAgent.requiresConnection)
        #expect(!SettingsPane.homeAgent.isAvailable(connected: false, preview: false, previewHost: false))
        #expect(SettingsPane.homeAgent.entry(connected: false, preview: false, previewHost: false) == .server)
        for term in ["Home Agent", "首页助手", "主动建议", "Home notifications"] {
            #expect(SettingsPane.allCases.filter { $0.matches(term) } == [.homeAgent])
        }
    }
}
