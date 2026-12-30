#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

/// Drive the ordinary composer's own source picker and attached confirmation.
/// Only walk this invisible window's AX tree. No events go to a global queue.
@MainActor private final class HostToolClicks {
    let view: ChatTimelineFixture
    let peer: FollowWindowPeer
    let proofs: MessageLocationTests.Proofs
    let workspace: Workspace

    init(_ workspace: Workspace, peer: FollowWindowPeer, proofs: MessageLocationTests.Proofs) throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        // Never run a packaged helper if an AppKit callback loses its task local.
        try #require(Bundle.main.url(forResource: "aides-service", withExtension: nil) == nil)
        try #require(LocalPairingFixture.current != nil && ServerClient.testSession === peer.session)
        self.workspace = workspace
        self.peer = peer
        self.proofs = proofs
        view = ChatTimelineFixture(workspace: workspace, chat: peer.chat)
    }

    func type(_ text: String) async throws {
        try await view.settle { self.view.find(ComposerTextView.self).count == 1 }
        let editor = try #require(view.find(ComposerTextView.self).first)
        try #require(view.window.makeFirstResponder(editor))
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await view.settle { editor.string == text }
    }

    func openSources() async throws {
        let label = L10n.text("Context for next message")
        try await view.waitForElement {
            ($0.accessibilityLabel?() == label || $0.accessibilityTitle?() == label) &&
                $0.accessibilityPerformPress?() == true
        }
        try await view.settle { self.view.window.attachedSheet != nil }
    }

    private func node(_ identifier: String) -> AnyObject? {
        guard var sheet = view.window.attachedSheet else { return nil }
        while let nested = sheet.attachedSheet { sheet = nested }
        guard let content = sheet.contentView else { return nil }
        content.layoutSubtreeIfNeeded()
        _ = content.accessibilityHitTest(sheet.convertPoint(toScreen: .init(x: 22, y: 22)))
        var pending: [AnyObject] = [content]
        var seen = Set<ObjectIdentifier>()
        while let item = pending.popLast(), seen.count < 1800 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            if item.accessibilityIdentifier?() == identifier { return item }
            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return nil
    }

    @discardableResult
    func control(_ id: String, enabled: Bool? = nil,
                 at location: Testing.SourceLocation = #_sourceLocation) async throws -> AnyObject {
        try await view.settle(sourceLocation: location) {
            guard let item = self.node(id) else { return false }
            return enabled == nil || item.isAccessibilityEnabled?() == enabled
        }
        return try #require(node(id), sourceLocation: location)
    }

    func press(_ id: String, at location: Testing.SourceLocation = #_sourceLocation) async throws {
        let item = try await control(id, enabled: true, at: location)
        // Do not repeat a press while waiting for SwiftUI to dismiss a sheet.
        // NSSwitch sometimes returns false after delivering the action.
        if let toggle = item as? NSSwitch {
            try #require(toggle.state == .off, sourceLocation: location)
            _ = toggle.accessibilityPerformPress()
        } else {
            let acted = item.accessibilityPerformPress?() == true
            try #require(acted, sourceLocation: location)
        }
        try await view.settle()
    }

    func requireUnsent(_ text: String) throws {
        try #require(peer.initialBodies.isEmpty && peer.initialSubmissions.isEmpty && proofs.calls.isEmpty)
        try #require(peer.state.tasks.isEmpty && workspace.pendingSubmission(in: peer.chat.id) == nil)
        try #require(view.find(ComposerTextView.self).first?.string == text)
    }

    func stage(_ identifier: String, text: String) async throws {
        try #require(workspace.turnSelections[peer.chat.id] == nil)
        try requireUnsent(text)
        try await press("chat-context-use-once")
        try await view.settle { self.view.window.attachedSheet == nil }
        try await view.waitForElement { $0.accessibilityIdentifier?() == identifier }
        try requireUnsent(text)
    }

    func review(_ text: String) async throws {
        try await view.press("chat-send-draft")
        try await control("chat-agent-tool-message")
        try await control("chat-agent-tool-confirm", enabled: true)
        try requireUnsent(text)
    }

    func back(_ text: String) async throws {
        try await press("chat-agent-tool-cancel")
        try await view.settle { self.view.window.attachedSheet == nil }
        try requireUnsent(text)
    }

    func send(_ text: String, offer: AgentToolOffer, path: String) async throws -> TurnSelection {
        struct Body: Decodable {
            let text: String
            let selection: TurnSelection
            let agentToolProof: String
        }
        try requireUnsent(text)
        try await press("chat-agent-tool-confirm")
        try await view.settle {
            !self.workspace.isWorking && self.view.window.attachedSheet == nil &&
                (!self.peer.initialPaths.isEmpty || self.workspace.error != nil)
        }
        try #require(proofs.calls == [[offer.workspace.uuidString, offer.host.uuidString]])
        try #require(peer.initialPaths == ["/api/v1/chats/" + peer.chat.id.uuidString + "/" + path])
        let data = try #require(peer.initialBodies.first)
        let body = try AppJSON.decoder().decode(Body.self, from: data)
        #expect(body.agentToolProof == proofs.value && body.text == text)
        try await view.settle {
            self.workspace.turnSelections[self.peer.chat.id] == nil &&
                self.view.find(ComposerTextView.self).first?.string == ""
        }
        #expect(peer.initialSubmissions.count == 1 && peer.state.tasks.count == 1)
        #expect(workspace.pendingSubmission(in: peer.chat.id) == nil)
        return body.selection
    }
}

extension MessageLocationTests {
    enum ToolClick: CaseIterable { case web, terminal, both, expired }

    @Test(arguments: ToolClick.allCases)
    func hostToolClicks(_ mode: ToolClick) async throws {
        try await withToolHost { workspace, peer, _, _, offer, proofs in
            peer.contextOptions?.agentTerminalVersion = 2
            let ui = try HostToolClicks(workspace, peer: peer, proofs: proofs)
            defer { ui.view.window.close() }
            let id = peer.chat.id
            let text = "Check the example."
            let web = mode != .terminal
            let terminal = mode != .web
            try await ui.type(text)
            try await ui.openSources()
            try await ui.control("chat-agent-web", enabled: true)
            try await ui.control("chat-agent-terminal", enabled: true)
            if web { try await ui.press("chat-agent-web") }
            if terminal {
                try await ui.press("chat-agent-terminal")
                try await ui.control("chat-agent-terminal-limit")
            }
            try await ui.stage("chat-agent-tool-review", text: text)
            let grant = try #require(workspace.turnSelections[id]?.agentTools)
            try #require(grant.web == web && grant.terminal == terminal)
            #expect(grant.terminalVersion == (terminal ? 2 : nil))
            try await ui.review(text)
            try await ui.control("chat-agent-tool-budget")
            if terminal { try await ui.control("chat-agent-terminal-session") }
            try await ui.back(text)
            #expect(workspace.turnSelections[id]?.agentTools == grant)
            try await ui.review(text)
            if mode == .expired {
                // The desktop has not yet received the host's new options.
                // It must check the exact grant again before issuing a proof.
                let before = peer.contextRequests
                peer.contextOptions?.agentTerminalVersion = nil
                try await ui.press("chat-agent-tool-confirm")
                try await ui.view.settle {
                    !workspace.isWorking && peer.contextRequests > before && workspace.error != nil
                }
                #expect(workspace.error == ChatAgentToolReview.changed)
                try ui.requireUnsent(text)
                return
            }
            let route = terminal ? "agent-terminal-v2" : "agent-tools-v1"
            let sent = try await ui.send(text, offer: offer, path: route)
            #expect(sent.agentTools == grant && sent.permitsAgentTools && sent.chatBrowse == nil)
        }
    }
}
#endif
