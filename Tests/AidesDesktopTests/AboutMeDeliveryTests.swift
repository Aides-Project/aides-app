#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension FollowUpInteractionTests {
    /// The same composer, route chooser state and HTTP encoder as a paired
    /// desktop. The peer intercepts every request, including failed attempts.
    @Test(arguments: ["positive", "switch", "interrupted", "legacy", "conflict", "slow"])
    func aboutMePairedDelivery(_ scenario: String) async throws {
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
            let text = "Write a short introduction for me."
            let editor = try await type(text, in: view)
            let local = try #require(ChatModelRoute(peer.model, in: workspace.state))
            try await view.settle { workspace.chatRoutesSeen[chat.id] == local }
            @MainActor func capture(_ name: String) throws {
                if let root = ProcessInfo.processInfo.environment["AIDES_ABOUT_SCREENSHOTS"] {
                    try view.capture(to: URL(fileURLWithPath: root).appending(path: name + ".png"))
                }
            }
            @MainActor func selectName(hold: Bool = false) async throws {
                let target = try #require(ChatTurnTarget(workspace, chat: chat, model: peer.model))
                let picker = ChatContextPicker(workspace: workspace, chat: chat, model: peer.model,
                                               target: target, consume: { _ in })
                let panel = NSHostingView(rootView: picker.frame(width: 648, height: 696).desktopWindowStyle())
                panel.frame = CGRect(x: 0, y: 0, width: 648, height: 696)
                view.host.addSubview(panel)
                defer { panel.removeFromSuperview() }
                @MainActor func button(_ key: String, enabled: Bool, press: Bool) async throws {
                    try await view.settle {
                        panel.layoutSubtreeIfNeeded()
                        _ = panel.accessibilityHitTest(view.window.convertPoint(toScreen: .init(x: 20, y: 20)))
                        return element(in: panel) { item in
                            guard item.accessibilityIdentifier?() == key,
                                  item.isAccessibilityEnabled?() == enabled else { return false }
                            return !press || item.accessibilityPerformPress?() == true
                        }
                    }
                }
                peer.holdNamePreview = hold
                try await button("name-review", enabled: true, press: true)
                if hold {
                    try await view.settle { peer.resumeNamePreview != nil }
                    try await button("chat-context-use-once", enabled: false, press: false)
                    try #require(view.window.makeFirstResponder(nil))
                    let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
                        context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
                    panel.keyDown(with: event)
                    try await view.settle()
                    try await button("chat-context-use-once", enabled: false, press: false)
                    #expect(workspace.turnSelections.isEmpty && peer.initialPaths.isEmpty)
                    if let root = ProcessInfo.processInfo.environment["AIDES_ABOUT_SCREENSHOTS"] {
                        let pixels = try #require(panel.bitmapImageRepForCachingDisplay(in: panel.bounds))
                        panel.cacheDisplay(in: panel.bounds, to: pixels)
                        let file = URL(fileURLWithPath: root).appending(path: "waiting.png")
                        try #require(pixels.representation(using: .png, properties: [:])).write(to: file)
                    }
                    return
                }
                try await button("chat-context-use-once", enabled: true, press: true)
                try await view.settle { workspace.turnSelections[chat.id]?.preferredName != nil }
            }
            if scenario == "slow" { try await selectName(hold: true) }
            try await selectName()
            try await view.waitForElement { $0.accessibilityIdentifier?() == "name-local-draft" }
            try #require(workspace.canSendName(in: chat.id, route: local, attached: false))
            let original = try #require(workspace.turnSelections[chat.id]?.preferredName)
            if scenario == "slow" {
                try peer.resumeNamePreview?()
                peer.resumeNamePreview = nil
                try await view.settle()
                #expect(workspace.turnSelections[chat.id]?.preferredName == original)
            }
            if scenario == "positive" { try capture("attached") }
            var failed = [String]()
            let path = "/api/v1/chats/" + chat.id.uuidString + "/preferred-name"
            if scenario == "switch" || scenario == "interrupted" || scenario == "legacy" || scenario == "conflict" {
                if scenario == "switch" {
                    let other = try #require(ChatModelRoute(cloud, in: workspace.state))
                    workspace.chatRoutesSeen[chat.id] = other
                    workspace.state.chats[0].modelID = cloud.id
                } else if scenario == "interrupted" {
                    workspace.connectionError = "Disconnected"
                    try await view.settle()
                    workspace.connectionError = nil
                } else {
                    peer.preferredNameResponse = scenario == "legacy" ? 404 : 409
                    try pressReturn(editor)
                    try await view.settle { !workspace.isWorking && !peer.initialPaths.isEmpty }
                    failed = [path]
                    let denial: NameDraftIssue = scenario == "legacy" ? .legacy : .changed
                    #expect(workspace.error == denial.text && workspace.nameDraftIssues[chat.id] == denial)
                    workspace.error = nil
                    peer.preferredNameResponse = 200
                }
                try await view.waitForElement { $0.accessibilityIdentifier?() == "name-draft-reselect" }
                #expect(workspace.nameDrafts.contains(chat.id) && workspace.turnSelections[chat.id] == nil)
                try await view.waitForElement {
                    $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == false
                }
                if scenario == "switch" {
                    try capture("switched")
                    try await view.waitForElement { $0.accessibilityIdentifier?() == "name-choose-local" }
                }
                try pressReturn(editor)
                try await view.settle()
                #expect(editor.string == text && peer.initialPaths == failed)
                try capture(scenario == "switch" ? "switched" : "blocked-" + scenario)
                if scenario == "switch" {
                    workspace.chatRoutesSeen[chat.id] = local
                    workspace.state.chats[0].modelID = local.modelID
                    try await view.settle()
                    try pressReturn(editor)
                    try await view.settle()
                    #expect(editor.string == text && peer.initialPaths.isEmpty)
                }
                try await selectName()
                try await view.waitForElement { $0.accessibilityIdentifier?() == "name-local-draft" }
                let fresh = try #require(workspace.turnSelections[chat.id]?.preferredName)
                #expect(fresh.ticket != original.ticket)
                #expect(workspace.canSendName(in: chat.id, route: local, attached: false))
            }
            try pressReturn(editor)
            try await view.settle { !workspace.isWorking && editor.string.isEmpty }
            #expect(peer.initialPaths == failed + [path])
            #expect(peer.attempts.isEmpty && !workspace.nameDrafts.contains(chat.id))
            let body = try #require(peer.initialBodies.last)
            let data = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(data["text"] as? String == text && data["approveCloud"] as? Bool == false)
            #expect(!String(decoding: body, as: UTF8.self).contains("Clover"))
        }
    }
}
#endif
