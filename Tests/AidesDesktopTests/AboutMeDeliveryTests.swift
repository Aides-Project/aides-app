#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension FollowUpInteractionTests {
    /// The same composer, route chooser state and HTTP encoder as a paired
    /// desktop. The peer intercepts every request, including failed attempts.
    @Test(arguments: ["local", "switch", "cloud", "interrupted", "lost"])
    func aboutMePairedDelivery(_ scenario: String) async throws {
        let suite = "draft-retirement-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: prefs)
        language.language = ["switch", "lost"].contains(scenario) ? .simplifiedChinese : .english
        let defaults = UserDefaults.standard
        let original = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var arguments = original
        arguments["aides.language"] = language.language.rawValue
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(original, forName: UserDefaults.argumentDomain) }
        try await DesktopLocalization.$shared.withValue(language) {
            try await assertRetiredDraft(scenario)
        }
    }

    private func assertRetiredDraft(_ scenario: String) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        peer.state.tasks = []
        peer.contextOptions = ContextOptions(revision: 8, items: [], supportsMessageOnly: true)
        peer.contextOptions?.supportsPreferredName = true
        let connection = CloudPreviewData.save(.openAIKey, to: &peer.state)
        try #require(peer.state.enableCloudConnection(connection) == true)
        let cloud = try #require(peer.state.chatModels.first { !$0.kind.isLocal })
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try await ServerClient.$testSession.withValue(peer.session) {
            try peer.activateWindow(workspace)
            workspace.files.stop()
            try #require(!workspace.isPreview)
            let chat = peer.chat
            let view = ChatTimelineFixture(workspace: workspace, chat: chat)
            defer { view.window.close() }
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-attachments" }
            let text = ccText("Write a short introduction for me.", "帮我写一段简短的自我介绍。")
            let editor = try await type(text, in: view)
            let local = try #require(ChatModelRoute(peer.model, in: workspace.state))
            try await view.settle { workspace.chatRoutesSeen[chat.id] == local }
            @MainActor func capture(_ name: String) throws {
                if let root = ProcessInfo.processInfo.environment["AIDES_ABOUT_SCREENSHOTS"] {
                    try view.capture(to: URL(fileURLWithPath: root).appending(path: name + ".png"))
                }
            }
            let target = try #require(ChatTurnTarget(workspace, chat: chat, model: peer.model))
            let ticket = UUID()
            var legacy = target.initialSelection(8)
            legacy.preferredName = PreferredNameUse(workspace: peer.cursor.workspaceID, device: peer.device,
                                                     chat: chat.id, revision: 1, ticket: ticket)
            let available = try #require(peer.contextOptions)
            #expect(!target.accepts(legacy, in: available))
            workspace.turnSelections[chat.id] = legacy
            try await view.waitForElement { $0.accessibilityIdentifier?() == "name-draft-remove" }
            if scenario == "switch" || scenario == "cloud" {
                if scenario == "cloud" { peer.state.chats[0].modelID = cloud.id }
                let other = try #require(ChatModelRoute(cloud, in: workspace.state))
                workspace.chatRoutesSeen[chat.id] = other
                workspace.state.chats[0].modelID = cloud.id
            } else if scenario == "interrupted" {
                workspace.connectionError = "Disconnected"
                try await view.settle()
                workspace.connectionError = nil
            } else if scenario == "lost" {
                workspace.turnSelections[chat.id] = nil
            }
            try await view.settle()
            try await view.waitForElement {
                $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == false
            }
            try pressReturn(editor)
            try await view.settle()
            #expect(editor.string == text && peer.initialPaths.isEmpty && peer.attempts.isEmpty)
            #expect(workspace.hasRetiredName(in: chat.id))
            try capture("draft-" + scenario)
            if scenario == "switch" {
                workspace.chatRoutesSeen[chat.id] = local
                workspace.state.chats[0].modelID = local.modelID
                try await view.settle()
            }
            try await view.waitForElement {
                $0.accessibilityIdentifier?() == "name-draft-remove" && $0.accessibilityPerformPress?() == true
            }
            try await view.settle { !workspace.hasRetiredName(in: chat.id) }
            #expect(editor.string == text && peer.initialPaths.isEmpty && peer.attempts.isEmpty)
            if scenario == "cloud" {
                struct CloudDraft: Decodable {
                    let text: String
                    let modelID: UUID
                    let expectedRoute: ChatModelRoute
                    let approveCloud: Bool
                    let selection: TurnSelection?
                }
                try await view.waitForElement {
                    $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == true
                }
                try await view.settle()
                #expect(workspace.state.chats[0].modelID == cloud.id && workspace.turnSelections[chat.id] == nil)
                #expect(editor.string == text && peer.initialSubmissions.isEmpty && peer.attempts.isEmpty)
                try capture("draft-cloud-unlinked")
                try pressReturn(editor)
                try await view.settle { !workspace.isWorking && editor.string.isEmpty }
                try await view.settle()
                #expect(peer.initialPaths == ["/api/v1/chats/" + chat.id.uuidString + "/messages"])
                #expect(peer.initialSubmissions.count == 1 && peer.initialBodies.count == 1 && peer.attempts.isEmpty)
                let body = try #require(peer.initialBodies.first)
                let sent = try AppJSON.decoder().decode(CloudDraft.self, from: body)
                #expect(sent.text == text && sent.modelID == cloud.id && sent.approveCloud)
                #expect(sent.expectedRoute == ChatModelRoute(cloud, in: workspace.state))
                #expect(sent.selection == nil)
                let wire = String(decoding: body, as: UTF8.self)
                #expect(!wire.contains("preferredName") && !wire.contains(ticket.uuidString))
            } else if scenario == "local" {
                // Removing a stale selection never sends. Only a fresh,
                // explicit message-only choice and Return can send this turn.
                workspace.turnSelections[chat.id] = target.messageOnlySelection(8)
                try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-message-only-review" }
                try pressReturn(editor)
                try await view.settle { !workspace.isWorking && editor.string.isEmpty }
                #expect(peer.initialPaths == ["/api/v1/chats/" + chat.id.uuidString + "/message-only"])
                let body = try #require(peer.initialBodies.last)
                #expect(!String(decoding: body, as: UTF8.self).contains("preferredName"))
            }
        }
    }
}
#endif
