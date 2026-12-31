#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

// RecoveryFixture and this window share FollowWindowPeer's serialized suite.
extension MessageLocationTests {
    enum ReopenedReceipt: String, CaseIterable {
        case missing, onCheck, onOpen
    }

    @Test(arguments: ReopenedReceipt.allCases, [false, true])
    func submissionRecoveryWindow(_ result: ReopenedReceipt, chinese: Bool) async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let suite = "synthetic.submission." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let locale = DesktopLocalization(preferences: preferences)
        locale.language = chinese ? .simplifiedChinese : .english
        let defaults = UserDefaults.standard, key = UserDefaults.argumentDomain
        let prior = defaults.volatileDomain(forName: key)
        defer { defaults.setVolatileDomain(prior, forName: key) }
        var domain = prior
        domain["aides.language"] = locale.language.rawValue
        defaults.setVolatileDomain(domain, forName: key)

        try await DesktopLocalization.$shared.withValue(locale) {
            try await RecoveryFixture.run { fixture in
                let peer = fixture.peer
                // Keep the timeline mounted when the missing user message appears.
                peer.state.chats[0].messages = [peer.origin, Message("Earlier reply.", role: .assistant)]
                var stale = peer.state
                let original = try #require(ChatModelRoute(peer.model, in: peer.state))
                let id = try await fixture.interrupt(delivered: result != .missing)
                let delivery = ChatSubmission.messageID(device: peer.device, chat: fixture.chat, request: id)
                try fixture.verifyOnlyIdentity(id)
                let first = try AppJSON.decoder().decode(Submission.self, from: #require(peer.initialBodies.first))
                #expect(first.expectedRoute == original && first.approveCloud && first.text == fixture.question)
                if result != .missing {
                    try #require(peer.task.modelID == original.modelID && peer.chat.messages.last?.id == delivery)
                    peer.state.tasks[0].status = .completed
                }

                // A different picker selected B before this client reopened.
                // Its bootstrap need not include the earlier receipt yet.
                peer.model = fixture.other
                peer.state.chats[0].modelID = fixture.other.id
                stale.chats[0].modelID = fixture.other.id
                peer.state.revision += 1
                let opening = result == .onOpen ? peer.state : stale
                try await fixture.open(snapshot: opening) { workspace in
                    try #require(workspace.restoredSubmission(in: fixture.chat))
                    let view = ChatTimelineFixture(workspace: workspace, chat: opening.chats[0],
                                                   width: 410, height: 720, dark: chinese, type: .init(ui: 17))
                    defer { view.window.close() }
                    let test = ReopenedChat(view: view, fixture: fixture, workspace: workspace, request: id,
                                            prefix: (chinese ? "zh-" : "en-") + result.rawValue)
                    let draft = result == .onOpen ? (chinese ? "新问题，请列出日期。" : "New question for B.") : fixture.question
                    try await test.check(result, receipt: delivery, draft: draft, useReturn: chinese)
                }
                try await fixture.open { next in
                    #expect(next.pendingSubmission(in: fixture.chat) == nil)
                    #expect(peer.initialBodies.count == 2 && peer.attempts.isEmpty)
                }
            }
        }
    }
}

@MainActor private struct ReopenedChat {
    let view: ChatTimelineFixture
    let fixture: RecoveryFixture
    let workspace: Workspace
    let request: UUID
    let prefix: String
    let events = FollowUpInteractionTests()
    let checkID = "chat-submission-recheck"
    let resolveID = "chat-submission-resolve"

    private func control(_ id: String) -> AnyObject? {
        var found: AnyObject?
        _ = events.element(in: view.host) { node in
            guard node.accessibilityIdentifier?() == id else { return false }
            found = node
            return true
        }
        return found
    }

    private func capture(_ stage: String) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_SUBMISSION_EVIDENCE"] else { return }
        let file = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(prefix + "-" + stage + ".png")
        try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: file.path))
        try view.capture(to: file)
    }

    func check(_ result: MessageLocationTests.ReopenedReceipt, receipt: UUID, draft: String, useReturn: Bool) async throws {
        let peer = fixture.peer, chat = fixture.chat
        try await view.waitForElement {
            $0.accessibilityIdentifier?() == "chat-model-button" &&
                (($0.accessibilityValue?() as Any?) as? String)?.contains(fixture.other.localPickerName) == true
        }
        let field = try await events.type(draft, in: view)
        try await held(field, text: draft, receipt: result == .onOpen ? receipt : nil)
        try capture("before")
        if result != .onOpen {
            // A failed GET must leave the check in place. An online GET
            // refreshes the revision even if it still has no exact receipt.
            let failures = peer.readFailures
            peer.offlineReadback = true
            try await view.press(checkID)
            try await view.settle { !workspace.isWorking && peer.readFailures == failures + 1 }
            workspace.error = nil
            try await held(field, text: draft, receipt: nil)
            peer.offlineReadback = false
            try #require(workspace.state.revision < peer.state.revision)
            try await view.press(checkID)
            try await view.settle { !workspace.isWorking && workspace.state.revision == peer.state.revision }
            try await held(field, text: draft, receipt: result == .onCheck ? receipt : nil)
            #expect((control("chat-submission-unconfirmed") != nil) == (result == .missing))
            try capture("checked")
        }
        if result == .onCheck { try await endWithKeyboard(useReturn: useReturn) }
        else { try await view.press(resolveID) }
        try await view.waitForElement {
            $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == true
        }
        try await view.settle()
        try #require(workspace.pendingSubmission(in: chat) == nil && !workspace.isWorking)
        #expect(control(resolveID) == nil && control(checkID) == nil)
        #expect(view.window.firstResponder === field)
        try #require(field.string.utf8.elementsEqual(draft.utf8) && peer.initialSubmissions == [request])
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path) && peer.attempts.isEmpty)
        try capture("released")

        // Only a separate, deliberate send may create a new request for B.
        try events.pressReturn(field)
        try await view.settle { !workspace.isWorking && peer.initialBodies.count == 2 }
        let second = try AppJSON.decoder().decode(MessageLocationTests.Submission.self, from: peer.initialBodies[1])
        #expect(peer.initialSubmissions.last != request && peer.initialPaths.last?.hasSuffix("/local-reply") == true)
        #expect(second.modelID == fixture.other.id && second.expectedRoute == ChatModelRoute(fixture.other, in: peer.state))
        #expect(second.text.utf8.elementsEqual(draft.utf8) && !second.approveCloud && second.selection == nil)
        #expect(peer.state.tasks.last?.modelID == fixture.other.id && peer.attempts.isEmpty)
    }

    private func held(_ field: ComposerTextView, text: String, receipt: UUID?) async throws {
        try await view.waitForElement { $0.accessibilityIdentifier?() == resolveID && $0.isAccessibilityEnabled?() == true }
        try await view.waitForElement {
            $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == false
        }
        if receipt == nil { try #require(control(checkID)?.isAccessibilityEnabled?() == true) }
        else { #expect(control(checkID) == nil) }
        let reads = fixture.peer.readFailures
        try events.pressReturn(field)
        try events.pressReturn(field, flags: .command)
        try await view.settle()
        let status = try #require(workspace.pendingSubmission(in: fixture.chat))
        #expect(status.request == request && status.receipt?.id == receipt && workspace.restoredSubmission(in: fixture.chat))
        #expect(field.string.utf8.elementsEqual(text.utf8) && fixture.peer.initialSubmissions == [request])
        #expect(fixture.peer.readFailures == reads && fixture.peer.attempts.isEmpty)
    }

    private func endWithKeyboard(useReturn: Bool) async throws {
        let window = view.window
        // Restart the native Tab loop after SwiftUI removes Check Again.
        // Never synthesize an AX press when keyboard focus is unavailable.
        try #require(window.makeFirstResponder(nil))
        try await view.settle()
        window.recalculateKeyViewLoop()
        var focused = false
        var stops = [String]()
        for _ in 0..<20 {
            window.selectNextKeyView(nil)
            try await Task.sleep(for: .milliseconds(120))
            view.host.layoutSubtreeIfNeeded()
            guard let button = control(resolveID), let rect = button.accessibilityFrame?() else { continue }
            if button.isAccessibilityFocused?() == true { focused = true; break }
            guard let responder = window.firstResponder as? NSView else { continue }
            let frame = responder.convert(responder.bounds, to: nil)
            stops.append("\(type(of: responder)) @ \(frame.midX),\(frame.midY)")
            if window.convertFromScreen(rect).contains(CGPoint(x: frame.midX, y: frame.midY)) { focused = true; break }
        }
        try #require(focused, "Tab did not reach End Check. Focus stops: \(stops)")
        let frame = try #require(control(resolveID)?.accessibilityFrame?())
        #expect(view.host.bounds.contains(view.host.convert(window.convertFromScreen(frame), from: nil)))
        let character = useReturn ? "\r" : " "
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: character, charactersIgnoringModifiers: character,
            isARepeat: false, keyCode: useReturn ? 36 : 49))
        window.sendEvent(event)
    }
}
#endif
