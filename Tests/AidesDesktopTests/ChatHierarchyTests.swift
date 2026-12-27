import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatHierarchyTests {
    @Test func setupAndRecoveryHaveOneModelEntryAndNeverSwitchTheRoute() throws {
        var state = AppState()
        let previous = UUID()
        func prompt(_ selected: UUID?, connected: Bool = true, changed: Bool = false) -> ChatModelPrompt {
            ChatModelPrompt(state: state, selected: selected, connected: connected, changed: changed)
        }
        #expect(prompt(nil) == .setup(replacing: false))
        #expect(!prompt(nil).showsPicker)
        #expect(prompt(previous) == .setup(replacing: true))
        #expect(!prompt(previous).showsPicker)
        #expect(prompt(previous, connected: false) == .disconnected)
        let local = ModelProfile(name: "Note · Model · 4-bit", kind: .mlx, endpoint: "", model: "test-4bit",
                                 supportsVision: true, downloadAvailable: true, contextLength: 64_000)
        state.models = [local]
        #expect(prompt(nil) == .choose)
        #expect(prompt(previous) == .replace(legacy: false))
        #expect(prompt(previous).showsPicker)
        #expect(prompt(local.id, changed: true) == .changed)
        #expect(prompt(local.id, changed: true).showsPicker)
        #expect(prompt(local.id) == .ready)
        let catalog = ChatModelCatalog(state)
        let row = try #require(catalog.rows.first)
        #expect(row.name == "Note · Model (4-bit)")
        #expect(catalog.detail(for: row, searching: true, language: .english).hasPrefix("Local Models\n"))
        #expect(state.models.first?.name == "Note · Model · 4-bit")
    }

    @Test func referencesOnlyAddContextForMatchingLiveNames() {
        let area = Area(name: "Lab", icon: .book, sortOrder: 0)
        let project = Project(name: "Study", areaID: area.id)
        let home = Chat(title: "Notes", role: .task)
        let first = Chat(title: "Notes", role: .project, projectID: project.id, areaID: area.id)
        let second = Chat(title: "Notes", role: .project, projectID: project.id, areaID: area.id)
        var state = AppState()
        state.areas = [area]
        state.projects = [project]
        state.chats = [home, first]
        #expect(ChatReferenceNames(state).title(first) == "Notes (Lab / Study)")
        state.chats.append(second)
        let names = ChatReferenceNames(state)
        #expect(names.title(first) != names.title(second))
        #expect(!names.title(home).contains("#"))
        state.chats[1].archivedAt = .now
        state.chats[2].archivedAt = .now
        #expect(ChatReferenceNames(state).title(home) == "Notes")
    }

    @Test func searchShowsTheSameProviderAndBillingAsReview() throws {
        var state = AppState()
        let plan = CloudPreviewData.save(.chatGPTSubscription, to: &state)
        #expect(state.enableCloudConnection(plan) == true)
        let catalog = ChatModelCatalog(state)
        let row = try #require(catalog.rows.first)
        let profile = try #require(state.chatModels.first)
        #expect(state.billingLabel(for: profile) == row.billing(in: DesktopLocalization.shared.language))
        for language in [AppLanguage.english, .simplifiedChinese] {
            let label = try #require(row.billing(in: language))
            #expect(label.contains("OpenAI"))
            #expect(label.contains(CloudConnectionMethod.chatGPTSubscription.displayLabel(in: language)))
            #expect(catalog.detail(for: row, searching: true, language: language).hasPrefix(label))
            #expect(!catalog.detail(for: row, searching: false, language: language).contains(label))
            #expect(!label.contains(" · "))
        }
    }
}
