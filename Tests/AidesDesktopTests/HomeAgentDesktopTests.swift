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

extension HomeAgentDesktopTests {
    @Test @MainActor func draftsAndConversationTargetsNeverFallThroughToAnotherVersion() {
        var first = HomeAgentItem(id: "a", version: "a1", kind: .meeting)
        first.chatID = UUID()
        let other = HomeAgentItem(id: "b", version: "b1", kind: .approval)
        let newer = HomeAgentItem(id: "a", version: "a2", kind: .meeting)
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 2)
        snapshot.items = [first, other]
        let reading = HomeAgentReading()
        reading.draft = "Unrelated"
        reading.reply(to: first, in: snapshot)
        reading.draft = "Why now?"
        reading.reply(to: other, in: snapshot)
        #expect(reading.draft.isEmpty)
        reading.draft = "OK"
        reading.reply(to: first, in: snapshot)
        #expect(reading.draft == "Why now?")
        let request = reading.question(in: snapshot)
        #expect(request?.itemID == first.id && request?.version == first.version)
        #expect(request?.conversationID != nil)
        snapshot.items = [newer, other]
        #expect(reading.question(in: snapshot) == nil)
        #expect(reading.draft == "Why now?")
        reading.overview()
        #expect(reading.draft == "Unrelated")
        #expect(reading.question(in: snapshot)?.itemID == nil)
        reading.reply(to: newer, in: snapshot)
        #expect(reading.draft.isEmpty)
        reading.reply(to: other, in: snapshot)
        #expect(reading.draft == "OK")
    }

    @Test @MainActor func repliesOnlyResumeExactLiveConversations() throws {
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 1)
        let item = HomeAgentItem(id: "a", version: "2", kind: .waiting)
        var current = HomeAgentConversation()
        current.itemID = item.id
        current.itemVersion = item.version
        current.turns.append(.init(question: "Q", answer: "A"))
        var archived = HomeAgentConversation()
        archived.archived = true
        archived.itemID = item.id
        archived.itemVersion = item.version
        snapshot.items = [item]
        snapshot.conversations = [current, archived]
        let reader = HomeAgentReading()
        reader.reply(to: item, in: snapshot)
        reader.draft = "Please explain"
        let request = try #require(reader.question(in: snapshot))
        #expect(request.conversationID == current.id)
        #expect(request.version == item.version)
        snapshot.conversations[0].archived = true
        #expect(reader.question(in: snapshot) == nil)
        snapshot.items = []
        #expect(reader.question(in: snapshot) == nil)
        #expect(reader.item(in: snapshot) == nil)
    }

    @Test @MainActor func homeModelOptionsOnlyOfferRunnableLocalModels() {
        let local = ModelProfile(name: "Local test", kind: .mlx, endpoint: "", model: "model", downloadAvailable: true)
        let removed = ModelProfile(name: "Missing", kind: .mlx, endpoint: "", model: "missing", downloadAvailable: false)
        let remote = ModelProfile(name: "Remote", kind: .mlx, endpoint: "", model: "remote", connectionID: UUID(), downloadAvailable: true)
        let unavailable = UUID()
        let choices = HomeAgentSettingsView.options(current: unavailable, models: [local, removed, remote])
        #expect(choices.filter { !$0.disabled }.map(\.value) == [nil, local.id])
        #expect(choices.first { $0.value == unavailable }?.disabled == true)
    }
}
