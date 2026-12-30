import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatInlineSubagentChoiceTests {
    @MainActor private final class Menu {
        var value: TurnSelection
        init(_ value: TurnSelection) { self.value = value }
        var binding: Binding<TurnSelection> { .init(get: { self.value }, set: { self.value = $0 }) }
    }

    @Test(arguments: [false, true])
    func onlyExplicitAcceptanceCanSkipTheSheetAndOnlyOnce(_ local: Bool) throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Draft", role: .task, areaID: UUID())
        let model: ModelProfile
        if local {
            model = ModelProfile(name: "Test", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
            workspace.state.models.append(model)
        } else {
            let account = try #require(workspace.state.cloudConnections?.first { $0.method == .chatGPTSubscription })
            let enabled = workspace.state.enableCloudConnection(account.id)
            try #require(enabled)
            model = try #require(workspace.state.chatModels.first { $0.connectionID == account.id })
        }
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        let source = UUID()
        func options(_ preview: String) -> ContextOptions {
            var result = ContextOptions(revision: 4, items: [TurnOption(source, .reference, "Brief", preview, eligible: true)])
            result.subagentVersion = 1
            result.sharedSubagentVersion = 1
            return result
        }
        let current = options("Monday")
        let menu = Menu(target.initialSelection(4))
        menu.value.approved = [source]
        menu.value.documents = [source]
        menu.value.lookup = !local
        let consent = ChatSubagentConsent(selection: menu.binding, compatible: true, local: local)
        consent.consent.wrappedValue = true
        let approval = workspace.submissionApproval(for: chat)
        let original = "Check the date in the selected brief."
        func preview(_ text: String, recipient: String = "Reviewed", changed: ContextOptions? = nil,
                     protection: ComparisonDraftGuard = .init()) -> ChatSharedSubagentReview? {
            ChatSharedSubagentReview(original: text, target: target, approval: approval, selection: menu.value,
                options: changed ?? current, recipient: recipient, localHost: local, protection: protection)
        }

        let shown = try #require(preview(original))
        var choice = ChatInlineSubagentChoice()
        #expect(menu.value.subagents == true && menu.value.sharedSubagentInput == nil)
        let withoutClick = choice.take(shown)
        #expect(withoutClick == nil)
        choice.confirm(shown, current: preview(original))
        #expect(choice.active && workspace.turnSelections[chat.id] == nil)
        workspace.state.revision += 1
        let refreshed = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        #expect(choice.stillValid(target: refreshed, localHost: local, original: original, recipient: "Reviewed",
            approval: approval, selection: menu.value, options: current))
        let verified = try #require(preview(original))
        let first = choice.take(verified)
        #expect(first?.matchesOriginal(original) == true)
        #expect(!choice.active && menu.value.sharedSubagentInput == nil)
        let second = choice.take(verified)
        #expect(second == nil)

        // A stale button captured from a previous render cannot approve
        // the replacement draft, model label or changed source preview.
        let changes = [
            preview(original + " "), preview(original, recipient: "New recipient"),
            preview(original, changed: options("Tuesday"))
        ]
        for changed in changes {
            let other = try #require(changed)
            choice.confirm(shown, current: other)
            #expect(!choice.active)
            choice.confirm(shown, current: verified)
            let replaced = choice.take(other)
            #expect(replaced == nil && !choice.active)
        }
        choice.confirm(shown, current: nil)
        #expect(!choice.active)
        choice.confirm(shown, current: verified)
        choice.clear()
        let reopened = choice.take(verified)
        #expect(reopened == nil)

        var protected = ComparisonDraftGuard()
        protected.protect()
        #expect(preview(original, protection: protected) == nil)
        for text in ["", "   ", "Compare.\nI1: left\nI2: right", "I2: incomplete"] {
            #expect(preview(text) == nil)
        }
        for text in ["Do not delegate.", "The planner must not receive these prices.",
                     "Local processing only. " + original, "Compare.\nQuote A: 1\nQuote B: 2",
                     "1. 领票\n2. 入场\n3. 离场", "星期一：排练"] {
            let pending = try #require(preview(text))
            #expect(pending.original == text)
            let permission = choice.take(pending)
            #expect(permission == nil)
            #expect(preview(text, protection: protected) == nil)
        }
        var oldHost = current
        oldHost.sharedSubagentVersion = nil
        #expect(preview(original, changed: oldHost) == nil)
        choice.confirm(shown, current: verified)
        let next = Chat(title: "Next", role: .task, areaID: chat.areaID)
        let otherChat = try #require(ChatTurnTarget(workspace, chat: next, model: model))
        #expect(!choice.stillValid(target: otherChat, localHost: local, original: original, recipient: "Reviewed",
            approval: approval, selection: menu.value, options: current))
        menu.value.remove(source)
        #expect(!choice.stillValid(target: refreshed, localHost: local, original: original, recipient: "Reviewed",
            approval: approval, selection: menu.value, options: current))
        #expect(preview(original) == nil)
    }
}
