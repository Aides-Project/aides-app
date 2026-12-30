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
        find { $0.accessibilityIdentifier?() == identifier }
    }

    private func find(_ matches: (AnyObject) -> Bool) -> AnyObject? {
        guard var sheet = view.window.attachedSheet else { return nil }
        while let nested = sheet.attachedSheet { sheet = nested }
        guard let content = sheet.contentView else { return nil }
        content.layoutSubtreeIfNeeded()
        _ = content.accessibilityHitTest(sheet.convertPoint(toScreen: .init(x: 22, y: 22)))
        var pending: [AnyObject] = [content]
        var seen = Set<ObjectIdentifier>()
        while let item = pending.popLast(), seen.count < 1800 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            if matches(item) { return item }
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

private extension HostToolClicks {
    func pick(_ id: String, label: String, excluding: String? = nil) async throws {
        let item = try await control(id, enabled: true)
        let trigger = try #require(item as? DesktopPickerTrigger)
        try #require(trigger.accessibilityPerformPress())
        let popup = trigger.window?.childWindows?.first { $0 is DesktopPickerPanel }
        let panel = try #require(popup as? DesktopPickerPanel)
        let rows = try #require(panel.contentView?.accessibilityChildren() as? [DesktopPickerButton])
        if let excluding {
            #expect(!rows.contains { $0.accessibilityLabel() == excluding })
        }
        let row = try #require(rows.first { $0.accessibilityLabel() == label })
        try #require(row.accessibilityPerformPress())
        try await view.settle { trigger.accessibilityValue() as? String == label }
    }

    func addChat(title: String, first: String, last: String? = nil, excluding: String? = nil) async throws {
        try await press("chat-browse-add")
        try await control("chat-browse-use", enabled: false)
        try await pick("chat-browse-chat", label: title, excluding: excluding)
        try await control("chat-browse-use", enabled: false)
        try await pick("chat-browse-first", label: first)
        let end = try await control("chat-browse-last")
        let trigger = try #require(end as? DesktopPickerTrigger)
        #expect(trigger.accessibilityValue() as? String == first)
        if let last { try await pick("chat-browse-last", label: last) }
        try await press("chat-browse-use")
        try await control("chat-browse-add")
        try #require(workspace.turnSelections[peer.chat.id] == nil)
    }

    func expectSummary(_ labels: [String]) async throws {
        for text in labels {
            try await view.settle {
                self.find {
                    $0.accessibilityLabel?() == text || $0.accessibilityTitle?() == text ||
                        ($0.accessibilityRole?() == .staticText && ($0.accessibilityValue?() as String?) == text)
                } != nil
            }
        }
    }
}

extension MessageLocationTests {
    @Test(arguments: [false, true])
    func hostBrowseClicks(stale: Bool) async throws {
        try await withToolHost(.chatGPT) { workspace, peer, _, _, offer, proofs in
            peer.contextOptions?.chatBrowse = offer
            peer.state.chats[0].messages = [
                Message("Unselected opening", role: .user), Message("Friday", role: .assistant),
                Message("First date", role: .user), Message("Monday", role: .assistant),
                Message("Revised date", role: .user), Message("Tuesday", role: .assistant)
            ]
            let area = Area(name: "Planning", icon: .folder, sortOrder: 0)
            var other = Chat(title: peer.chat.title, role: .task, areaID: area.id)
            other.messages = [
                Message("Backup date", role: .user), Message("Wednesday", role: .assistant),
                Message("Unselected ending", role: .user), Message("Thursday", role: .assistant)
            ]
            peer.state.areas = [area]
            peer.state.chats.append(other)
            workspace.state = peer.state
            let source = peer.chat
            let names = ChatReferenceNames(peer.state)
            let here = ccText("This chat · ", "本聊天 · ") + names.title(source)
            let elsewhere = names.title(other)
            try #require(names.title(source) != elsewhere)
            let ui = try HostToolClicks(workspace, peer: peer, proofs: proofs)
            defer { ui.view.window.close() }
            let original = "Which date did I choose?"
            try await ui.type(original)
            try await ui.openSources()
            try await ui.addChat(title: here, first: "2. First date", last: "3. Revised date")
            try await ui.addChat(title: elsewhere, first: "1. Backup date", excluding: here)
            try await ui.stage("chat-browse-review", text: original)
            let grant = try #require(workspace.turnSelections[source.id]?.chatBrowse)
            let ranges = try #require(grant.ranges(in: peer.state))
            try #require(ranges.count == 2)
            #expect(ranges[0].messages.map(\.id) == source.messages.dropFirst(2).map(\.id))
            #expect(ranges[1].messages.map(\.id) == other.messages.prefix(2).map(\.id))
            try await ui.review(original)
            try await ui.expectSummary([here, elsewhere, ranges[0].label, ranges[1].label])
            try await ui.back(original)
            let edited = "Which dates were the final and backup choices?"
            try await ui.type(edited)
            try await ui.review(edited)
            try await ui.expectSummary([here, elsewhere])
            if stale {
                // Same ID and length but different text invalidates the whole grant.
                workspace.state.chats[1].messages[1] = Message("Different", role: .assistant, id: other.messages[1].id)
                workspace.state.revision += 1
                try await ui.control("chat-agent-tool-confirm", enabled: false)
                try await ui.back(edited)
                return
            }
            let sent = try await ui.send(edited, offer: offer, path: "browse-reply")
            #expect(sent.chatBrowse == grant && sent.permitsChatBrowse && sent.lookup && sent.agentTools == nil)
        }
    }
}
#endif
