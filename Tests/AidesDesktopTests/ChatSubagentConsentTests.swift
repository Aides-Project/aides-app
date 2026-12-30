import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatSubagentConsentTests {
    @MainActor private final class Staged {
        var value: TurnSelection
        init(_ selection: TurnSelection) { value = selection }
        var binding: Binding<TurnSelection> { Binding(get: { self.value }, set: { self.value = $0 }) }
    }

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
    func toggleGrantsNoOtherToolOrSource(_ local: Bool) throws {
        let workspace = Workspace(preview: true)
        let route = try target(workspace, local: local)
        let file = TurnOption(UUID(), .reference, "Quote", "", eligible: true)
        let options = modern([file])
        let state = Staged(route.initialSelection(options.revision))
        state.value.approved = [file.id]
        state.value.documents = [file.id]
        let before = ChatReviewBaseline(state.value)
        let toggle = ChatSubagentConsent(selection: state.binding, compatible: true, local: local,
                                        supported: route.supportsSubagents(in: options))
        #expect(!toggle.consent.wrappedValue && !state.value.lookup)
        toggle.consent.wrappedValue = true
        #expect(before.matches(state.value))
        state.value.setLookup(true)
        #expect(state.value.lookup && !toggle.consent.wrappedValue)
        let initial = ChatReviewBaseline(state.value)
        toggle.consent.wrappedValue = true
        #expect(toggle.consent.wrappedValue && state.value.lookup && state.value.subagents == true)
        #expect(state.value.approved == [file.id] && state.value.documents == [file.id])
        #expect(state.value.sharedSubagentInput == nil && state.value.delivery == nil)
        #expect(route.accepts(state.value, in: options))
        #expect(!initial.matches(state.value))
        var invalid = state.value
        invalid.lookup = false
        #expect(!route.accepts(invalid, in: options))
        toggle.consent.wrappedValue = false
        #expect(initial.matches(state.value))
        #expect(state.value.lookup)
        #expect(route.accepts(state.value, in: ContextOptions(revision: 4, items: [file])))
        toggle.consent.wrappedValue = true
        state.value.remove(file.id)
        #expect(!toggle.consent.wrappedValue && state.value.lookup && state.value.hasChoices)
        toggle.consent.wrappedValue = true
        if local {
            state.value.includeLocal(file)
            #expect(state.value.lookup && state.value.subagents == nil)
            #expect(initial.matches(state.value))
            toggle.consent.wrappedValue = true
        }
        #expect(toggle.consent.wrappedValue)
        state.value.setLookup(false)
        #expect(!toggle.consent.wrappedValue && !state.value.lookup)
        state.value.setLookup(true)
        #expect(!toggle.consent.wrappedValue && state.value.lookup)
    }

    @Test(arguments: [false, true])
    func bothHostVersionsAreRequiredAndVersionChangesInvalidateTheGrant(_ local: Bool) throws {
        let workspace = Workspace(preview: true)
        let route = try target(workspace, local: local)
        let latest = modern()
        var unapproved = route.initialSelection(4)
        unapproved.setLookup(true)
        let approved = try #require(unapproved.grantingSubagents(local: local))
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
                let state = Staged(unapproved)
                let disabled = ChatSubagentConsent(selection: state.binding, compatible: true,
                                                    local: local, supported: route.supportsSubagents(in: stale))
                disabled.consent.wrappedValue = true
                #expect(ChatReviewBaseline(unapproved).matches(state.value))
            }
        }
        let state = Staged(unapproved)
        let incompatible = ChatSubagentConsent(selection: state.binding, compatible: false, local: local)
        incompatible.consent.wrappedValue = true
        #expect(ChatReviewBaseline(unapproved).matches(state.value))
    }

    @Test(arguments: [false, true])
    func reviewedInputCannotReopenInContextOrSurviveEdits(_ local: Bool) throws {
        let workspace = Workspace(preview: true)
        let route = try target(workspace, local: local)
        var plain = route.initialSelection(4)
        plain.setLookup(true)
        let menu = try #require(plain.grantingSubagents(local: local))
        let options = modern()
        var submitted = menu
        submitted.sharedSubagentInput = SharedSubagentInput("Compare the available dates.")
        try #require(submitted.sharedSubagentInput != nil)
        #expect(!route.accepts(submitted, in: options))
        #expect(submitted.grantingSubagents(local: local) == nil)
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
        #expect(submitted.grantingSubagents(local: local) == nil)
        submitted.useOnlyMaterial(true)
        #expect(submitted.delivery == nil && submitted.subagents == nil && !submitted.lookup)
    }

    @Test func exclusiveSelectionsCannotBecomeGeneralLookups() {
        let changes: [(inout TurnSelection) -> Void] = [
            { $0.messageOnly = true }, { $0.selectedOnly = true }, { $0.analysisConnector = UUID() },
            { $0.sharedSubagentInput = SharedSubagentInput("Check these") },
            { $0.canvasSummary = CanvasSummarySelection(documentID: UUID(), version: 1, bindingID: UUID()) }
        ]
        for change in changes {
            var choice = TurnSelection(revision: 4)
            change(&choice)
            let initial = ChatReviewBaseline(choice)
            choice.setLookup(true)
            #expect(initial.matches(choice) && !choice.lookup)
        }
    }

    @Test func specialModesNeverEnableLocalLookupImplicitly() {
        let changes: [(inout TurnSelection) -> Void] = [
            { $0.messageOnly = true }, { $0.selectedOnly = true }, { $0.analysisDocuments = [UUID()] },
            { $0.record = UUID() }, { $0.reference = UUID() }, { $0.analysisConnector = UUID() }
        ]
        for change in changes {
            let state = Staged(TurnSelection(revision: 4))
            change(&state.value)
            let initial = ChatReviewBaseline(state.value)
            let toggle = ChatSubagentConsent(selection: state.binding, compatible: true, local: true)
            toggle.consent.wrappedValue = true
            #expect(initial.matches(state.value))
        }
    }

    #if DEBUG
    @Test func theMockProviderDoesNotOfferLocalSubtasks() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Draft", role: .task)
        let model = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "fixture")
        workspace.state.models.append(model)
        let route = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        #expect(!route.supportsSubagents(in: modern()))
        var plain = route.initialSelection(4)
        #expect(route.accepts(plain, in: modern()))
        plain.setLookup(true)
        let submitted = try #require(plain.grantingSubagents(local: true))
        #expect(!route.accepts(submitted, in: modern()))
    }

    @Test func narrowLargeTypeShowsTheReviewAndUnsupportedHostMessages() throws {
        let suite = "subtask-consent-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        let type = DesktopTypography(ui: DesktopTypography.uiRange.upperBound)
        try DesktopLocalization.$shared.withValue(localization) {
            for english in [false, true] {
                localization.language = english ? .english : .simplifiedChinese
                #expect(ChatSubagentConsent.finalReview.contains(english ? "go back to edit" : "返回编辑"))
                #expect(ChatSubagentConsent.finalReview.contains(english ? "Tool permissions" : "工具权限"))
                for marker in ["I1:", "I2:"] {
                    #expect(ChatSubagentConsent.finalReview.contains(marker))
                    #expect(ChatSharedSubagentReview.notice.contains(marker))
                }
                #expect(ChatSubagentConsent.unavailable.contains(english ? "unavailable" : "不可用"))
                for local in [false, true] {
                    var choice = TurnSelection(revision: 4)
                    choice.setLookup(true)
                    let enabled = try #require(choice.grantingSubagents(local: local))
                    let content = VStack(alignment: .leading, spacing: 12) {
                        ChatSubagentConsent(selection: .constant(enabled), compatible: true, local: local)
                        ChatSubagentConsent(selection: .constant(choice), compatible: true, local: local, supported: false)
                    }
                    .toggleStyle(.switch)
                    .font(type.uiFont(.body))
                    .environment(\.desktopTypography, type)
                    let narrow = try #require(ImageRenderer(content: content.frame(width: 340)).cgImage)
                    let wide = try #require(ImageRenderer(content: content.frame(width: 620)).cgImage)
                    #expect(narrow.width == 340 && wide.width == 620)
                    #expect(narrow.height > wide.height)
                }
            }
        }
    }
    #endif
}
