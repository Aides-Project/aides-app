import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatSubagentConsentTests {
    private func target(_ workspace: Workspace, local: Bool) throws -> ChatTurnTarget {
        let chat = Chat(title: "Draft", role: .task, areaID: UUID())
        let model: ModelProfile
        if local {
            model = ModelProfile(name: "Local", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
            workspace.state.models.append(model)
        } else {
            let subscription = try #require(workspace.state.cloudConnections?.first { $0.method == .chatGPTSubscription })
            let enabled = workspace.state.enableCloudConnection(subscription.id)
            try #require(enabled)
            model = try #require(workspace.state.chatModels.first { $0.connectionID == subscription.id })
        }
        return try #require(ChatTurnTarget(workspace, chat: chat, model: model))
    }

    private func modern(_ items: [TurnOption] = []) -> ContextOptions {
        var options = ContextOptions(revision: 4, items: items)
        options.subagentVersion = 1
        options.sharedSubagentVersion = 1
        return options
    }

    @Test(arguments: [false, true])
    func removingASourceRevokesTheRestoredDelegation(_ local: Bool) throws {
        let workspace = Workspace(preview: true)
        let route = try target(workspace, local: local)
        let file = TurnOption(UUID(), .reference, "Quote", "", eligible: true)
        let options = modern([file])
        var restored = route.initialSelection(options.revision)
        restored.approved = [file.id]
        restored.documents = [file.id]
        restored.lookup = true
        restored.subagents = true
        try #require(route.accepts(restored, in: options))
        #expect(!restored.acceptsIndividualReference)
        #expect(!file.canChoose(local: local, preview: "Quote", selection: restored))
        let previous = ChatReviewBaseline(restored)
        restored.remove(file.id)
        #expect(restored.acceptsIndividualReference)
        #expect(restored.subagents == nil && restored.lookup)
        #expect(restored.approved.isEmpty && restored.documents.isEmpty)
        #expect(!previous.matches(restored))
        if local {
            restored.includeLocal(file)
            #expect(restored.documents == [file.id] && restored.approved == [file.id])
            #expect(restored.lookup && restored.subagents == nil)
            #expect(!previous.matches(restored))
        }
    }

    @Test(arguments: [false, true])
    func bothHostVersionsAreRequiredAndVersionChangesInvalidateTheGrant(_ local: Bool) throws {
        let workspace = Workspace(preview: true)
        let route = try target(workspace, local: local)
        let latest = modern()
        var unapproved = route.initialSelection(4)
        unapproved.lookup = true
        var approved = unapproved
        approved.subagents = true
        let sources = ChatTurnSources()
        sources.loaded = route
        sources.options = latest
        #expect(sources.checked(approved, for: route, in: workspace.state))
        let versions: [Int?] = [nil, 1, 2]
        for base in versions {
            for shared in versions where base != 1 || shared != 1 {
                var stale = latest
                stale.subagentVersion = base
                stale.sharedSubagentVersion = shared
                sources.options = stale
                #expect(!route.supportsSubagents(in: stale))
                #expect(!sources.checked(approved, for: route, in: workspace.state))
                #expect(route.accepts(unapproved, in: stale))
            }
        }
    }

    @Test(arguments: [false, true])
    func submittedInputCannotBeRestoredAsAFreshGrant(_ local: Bool) throws {
        let workspace = Workspace(preview: true)
        let route = try target(workspace, local: local)
        var plain = route.initialSelection(4)
        plain.lookup = true
        var menu = plain
        menu.subagents = true
        let options = modern()
        var submitted = menu
        submitted.sharedSubagentInput = SharedSubagentInput("Compare the available dates.")
        try #require(submitted.sharedSubagentInput != nil)
        #expect(!route.accepts(submitted, in: options))
        #expect(!ChatReviewBaseline(menu).matches(submitted))
        var unmarked = submitted
        unmarked.subagents = nil
        #expect(!route.accepts(unmarked, in: options))
        submitted.clearSubagentConsent()
        #expect(ChatReviewBaseline(plain).matches(submitted))

        var draft = try #require(ComparisonDraft.inline("Compare offers.\nI1: 15 units.\nI2: 16 units."))
        draft.shareAll()
        submitted = menu
        submitted.delivery = draft.delivery
        #expect(!route.accepts(submitted, in: options))
        submitted.useOnlyMaterial(true)
        #expect(submitted.delivery == nil && submitted.subagents == nil && !submitted.lookup)
    }

    #if DEBUG
    @Test func theMockProviderDoesNotOfferLocalSubtasks() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Draft", role: .task)
        let model = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "fixture")
        workspace.state.models.append(model)
        let route = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        #expect(!route.supportsSubagents(in: modern()))
        var restored = route.initialSelection(4)
        #expect(route.accepts(restored, in: modern()))
        restored.lookup = true
        restored.subagents = true
        #expect(!route.accepts(restored, in: modern()))
    }
    #endif
}
