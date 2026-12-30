#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run only in a dedicated test process. No installed app, screen capture,
/// pairing, notification center, workspace directory or saved credentials.
extension HomeAgentDesktopTests {
    @Test(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_CONTINUATION_WINDOWS"] == "1"),
          arguments: [false, true], [false, true])
    @MainActor func isolatedHomeContinuationAuthorityReadback(_ replaceConnection: Bool, _ accepted: Bool) async throws {
        let peer = try FollowWindowPeer(cloud: true)
        defer { peer.close() }
        let workspace = peer.workspace
        let reference = HomeAgentTaskReference(chatID: peer.chat.id, taskID: peer.task.id,
                                               messageID: peer.origin.id, version: "current")
        let source = HomeTaskContinuation(conversationID: UUID(), task: reference, viewer: peer.device,
                                          origin: peer.device, attemptID: try #require(peer.task.followUpAttemptID))
        var snapshot = HomeAgentSnapshot(workspaceID: peer.cursor.workspaceID, revision: 1)
        snapshot.continuations = [source]
        workspace.home.preview(snapshot)
        func resolve() -> ChatFollowUpTarget? {
            ChatFollowUpTarget.fromHome(reference, conversation: source.conversationID, in: workspace)
        }
        let target = try #require(resolve())
        let session = try #require(ChatSession(workspace))
        let text = "Only check the dates."
        let edit = HomeTaskDraft(target)
        edit.text = text
        let consent = try #require(ChatFollowUpReview(target: target, mode: .steer, text: text, session: session))
        peer.loseAcknowledgement = accepted
        peer.dropBeforeDelivery = !accepted
        peer.offlineReadback = true
        try #require(await !workspace.sendFollowUp(text, to: target, mode: .steer, review: consent, homeDraft: edit))
        let delivery = try #require(workspace.pendingFollowUps[peer.chat.id])
        try #require(peer.readFailures > 0 && peer.attempts.first?.requestID == delivery.id)
        let retry = try #require(ChatFollowUpReview(target: target, mode: .steer, text: text, session: session,
                                                   retryID: delivery.id))
        if !accepted {
            // Same task, attempt and text, but another request's receipt.
            peer.state.chatFollowUps = [ChatFollowUp(id: UUID(), chatID: peer.chat.id, taskID: peer.task.id,
                originMessageID: peer.origin.id, attemptID: peer.task.followUpAttemptID, mode: .steer,
                text: text, sequence: 1, status: .received, queuedTaskID: nil)]
        }
        if replaceConnection {
            let model = peer.model
            let other = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1,
                                        credentialRevision: target.route.credentialRevision)
            peer.state.cloudConnections = [other]
            peer.state.models = [ModelProfile(id: model.id, name: model.name, kind: model.kind,
                endpoint: model.endpoint, model: model.model, hasCredential: true, connectionID: other.id)]
        } else {
            // The device can still check its receipt but may no longer follow up on this task.
            peer.state.tasks[0].followUpModes = []
        }
        peer.state.revision += 1
        peer.offlineReadback = false
        let confirmed = await workspace.checkFollowUp(delivery)
        #expect(confirmed == accepted && edit.recovered == accepted)
        #expect(edit.text == (accepted ? "" : text))
        #expect(workspace.pendingFollowUps[peer.chat.id]?.id == (accepted ? nil : delivery.id))
        #expect(!target.current(in: workspace))
        if replaceConnection {
            let next = try #require(resolve())
            #expect(next.route.modelID == target.route.modelID && next.route.model == target.route.model)
            #expect(next.route.connectionID != target.route.connectionID)
            #expect(!next.request(UUID(), mode: .steer, text: text, review: consent).approveCloud)
            #expect(!next.request(delivery.id, mode: .steer, text: text, review: retry).approveCloud)
            let replacement = HomeTaskDraft(next)
            replacement.text = text
            #expect(await !workspace.sendFollowUp(text, to: next, mode: .steer, review: accepted ? consent : retry,
                                                 retryID: accepted ? nil : delivery.id, homeDraft: replacement))
            #expect(replacement.text == text)
        } else {
            #expect(resolve() == nil)
        }
        if !accepted {
            #expect(await !workspace.sendFollowUp(text, to: target, mode: .steer, review: retry,
                                                 retryID: delivery.id, homeDraft: edit))
            #expect(edit.text == text && workspace.pendingFollowUps[peer.chat.id]?.id == delivery.id)
        }
        #expect(peer.attempts.count == 1 && peer.initialSubmissions.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_CONTINUATION_WINDOWS"] == "1"),
          arguments: ["sender", "second", "edited", "sameTarget"])
    @MainActor func isolatedHomeContinuationRecovery(_ checkout: String) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_HOME_EVIDENCE"])
        try #require(path.hasPrefix("/") && !CloudPreviewData.isPreview)
        _ = NSApplication.shared
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let suite = "home-recovery-\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(ChatFollowUpMode.steer.rawValue, forKey: ChatFollowUpMode.preferenceKey)
        try await checkContinuation(in: URL(fileURLWithPath: path), english: checkout != "sender",
                                    compact: false, defaults: prefs, recovery: checkout)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_CONTINUATION_WINDOWS"] == "1"))
    @MainActor func isolatedHomeContinuationWindows() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_HOME_EVIDENCE"])
        try #require(path.hasPrefix("/") && !CloudPreviewData.isPreview)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let args = UserDefaults.standard
        let old = args.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { args.setVolatileDomain(old, forName: UserDefaults.argumentDomain) }
        let requested = ProcessInfo.processInfo.environment["AIDES_HOME_CONTINUATION_LANGUAGE"]
        try #require(requested == nil || requested == "en" || requested == "zh-Hans")
        for english in [true, false] {
            let language: AppLanguage = english ? .english : .simplifiedChinese
            guard requested == nil || requested == language.rawValue else { continue }
            // The previous argument domain also overrides newly created suites.
            // Never derive the next override by reading a suite's old effective language.
            var domain = old
            domain["aides.language"] = language.rawValue
            args.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
            for compact in [true, false] {
                let suite = "home-continuation-\(UUID().uuidString)"
                let prefs = try #require(UserDefaults(suiteName: suite))
                defer { prefs.removePersistentDomain(forName: suite) }
                let localization = DesktopLocalization(preferences: prefs)
                localization.language = language
                try #require(localization.language == language)
                prefs.set(compact ? "dark" : "light", forKey: "aides.appearance")
                prefs.set(compact ? 18 : 13, forKey: DesktopTypography.uiKey)
                prefs.set(compact ? 23 : 16, forKey: DesktopTypography.contentKey)
                let mode: ChatFollowUpMode = compact ? .queue : .steer
                prefs.set(mode.rawValue, forKey: ChatFollowUpMode.preferenceKey)
                try await DesktopLocalization.$shared.withValue(localization) {
                    try await checkContinuation(in: directory, english: english, compact: compact, defaults: prefs)
                }
            }
        }
    }

    @MainActor private func checkContinuation(in directory: URL, english: Bool, compact: Bool,
                                              defaults: UserDefaults, recovery: String? = nil) async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let origin = PairedDevice(name: "Studio")
        peer.state.devices = [origin]
        peer.publish()
        let workspace = peer.workspace
        let reading = HomeAgentReading()
        let ref = HomeAgentTaskReference(chatID: peer.chat.id, taskID: peer.task.id,
                                        messageID: peer.origin.id, version: "v1")
        var thread = HomeAgentConversation()
        var turn = HomeAgentConversation.Turn(question: english ? "Which tasks are running?" : "哪些任务正在运行？",
                                              answer: english ? "Field notes is running." : "Field notes 正在运行。")
        turn.tasks = [ref]
        thread.turns = [turn]
        let source = HomeTaskContinuation(conversationID: thread.id, task: ref, viewer: peer.device,
                                          origin: origin.id, attemptID: try #require(peer.task.followUpAttemptID))
        var snapshot = HomeAgentSnapshot(workspaceID: peer.cursor.workspaceID, revision: 8)
        snapshot.conversations = [thread]
        snapshot.continuations = [source]
        var actions = [HomeAgentAction]()
        let api = HomeAgentAPI(fetch: { snapshot }, action: { action in
            actions.append(action)
            return snapshot
        }, claim: { _ in throw CancellationError() })
        workspace.home.connect(workspaceID: snapshot.workspaceID, deviceID: peer.device, revision: snapshot.revision,
                               api: api, notices: .disabled)
        defer { workspace.home.disconnect() }
        await workspace.home.refresh()
        reading.select(thread)
        let privateDraft = english ? "What about tomorrow?" : "明天呢？"
        reading.draft = privateDraft
        let original = "Existing chat draft."
        let scene = WorkspaceView(canvasWorkspace: workspace, updates: DesktopUpdates(), location: .home,
                                  page: .homeAgent, settings: nil, search: false, home: reading,
                                  chatDrafts: [peer.chat.id: original])
        let size = NSSize(width: compact ? 862 : 1150, height: compact ? 740 : 810)
        let host = NSHostingView(rootView: scene.frame(width: size.width, height: size.height)
            .desktopWindowStyle().defaultAppStorage(defaults))
        let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func settle() async throws {
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(55))
            }
        }
        func save(_ step: String) throws {
            guard recovery == nil else { return }
            try #require(!window.isVisible)
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let bytes = try #require(rep.representation(using: .png, properties: [:]))
            let name = (english ? "en" : "zh") + (compact ? "-compact-" : "-wide-") + step
            try bytes.write(to: directory.appendingPathComponent(name + ".png"), options: .withoutOverwriting)
        }
        try await settle()
        try save("home")
        try #require(hasControl("home-agent-task-source", in: host))
        try #require(hasControl("home-agent-edit-task", in: host, press: true))
        try await settle()
        try #require(actions.count == 1 && actions[0].action == .openTask && actions[0].task == ref)
        try #require(hasControl("home-task-edit-cancel", in: host))
        let editor = try #require(composer(in: host))
        try #require(editor.string.isEmpty && peer.attempts.isEmpty && peer.initialSubmissions.isEmpty)
        let text = english ? "Use the corrected dates." : "请按更正后的日期继续。"
        editor.insertText(text, replacementRange: .init(location: 0, length: 0))
        try await settle()
        try save("edit")
        if recovery == nil {
            let expected = compact ? (english ? "Queue after the current task" : "排在当前任务之后")
                                   : (english ? "Steer the current task" : "追加到当前任务")
            #expect(hasControl("chat-follow-up-send", in: host, label: expected))
        }
        if let recovery {
            // Use the same text, even in the same Home target, in a different
            // window. Neither of these facts proves which editor submitted it.
            let secondReading = HomeAgentReading()
            secondReading.select(thread)
            let duplicate = recovery == "sameTarget"
            let secondScene = WorkspaceView(canvasWorkspace: workspace, updates: DesktopUpdates(), location: .home,
                page: duplicate ? .homeAgent : .chat(peer.chat.id), settings: nil, search: false, home: secondReading,
                chatDrafts: [peer.chat.id: text])
            let second = NSHostingView(rootView: secondScene.frame(width: size.width, height: size.height)
                .desktopWindowStyle().defaultAppStorage(defaults))
            let other = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: .titled, backing: .buffered, defer: false)
            other.isReleasedWhenClosed = false
            other.contentView = second
            defer { other.close() }
            try await settle()
            if duplicate {
                try #require(hasControl("home-agent-edit-task", in: second, press: true))
                try await settle()
                let draft = try #require(composer(in: second))
                draft.insertText(text, replacementRange: .init(location: 0, length: 0))
                try await settle()
            }
            try #require(composer(in: second)?.string == text)
            peer.loseAcknowledgement = true
            peer.offlineReadback = true
            let send = english ? "chat-follow-up-alternate" : "chat-follow-up-send"
            try #require(hasControl(send, in: host, press: true))
            try await settle()
            try #require(peer.attempts.count == 1 && peer.state.chatFollowUps.count == 1 && peer.readFailures > 0)
            try #require(workspace.pendingFollowUps[peer.chat.id]?.id == peer.attempts.first?.requestID)
            #expect(!hasControl("chat-follow-up-retry", in: second))
            #expect(!hasControl("chat-follow-up-discard", in: second))
            workspace.error = nil
            peer.offlineReadback = false
            let edited = recovery == "edited"
            if edited {
                editor.insertText("New draft", replacementRange: .init(location: 0, length: editor.string.utf16.count))
                try await settle()
            }
            let checker: NSView = recovery == "sender" ? host : second
            try #require(hasControl("chat-follow-up-check", in: checker, press: true))
            try await settle()
            try #require(workspace.pendingFollowUps[peer.chat.id] == nil)
            #expect(composer(in: host)?.string == (edited ? "New draft" : original))
            #expect(hasControl("home-task-edit-cancel", in: host) == edited)
            #expect(composer(in: second)?.string == text)
            #expect(hasControl("home-task-edit-cancel", in: second) == duplicate)
            #expect(peer.attempts.count == 1 && peer.state.chatFollowUps.count == 1)
            #expect(!other.isVisible && !window.isVisible)
        } else if compact {
            peer.state.tasks[0].status = .completed
            peer.publish()
            try await settle()
            try save("changed")
            #expect(!hasControl("chat-send-draft", in: host) && !hasControl("chat-follow-up-send", in: host))
            #expect(editor.string == text)
            try #require(hasControl("home-task-edit-cancel", in: host, press: true))
            try await settle()
            #expect(composer(in: host)?.string == privateDraft && peer.attempts.isEmpty)
        } else {
            let send = english ? "chat-follow-up-alternate" : "chat-follow-up-send"
            try #require(hasControl(send, in: host, press: true))
            try await settle()
            let received = try #require(peer.attempts.first)
            #expect(peer.attempts.count == 1 && received.homeTask == source && received.text == text)
            #expect(received.mode == (english ? .queue : .steer))
            #expect(composer(in: host)?.string == original)
        }
        #expect(reading.draft == privateDraft && peer.initialSubmissions.isEmpty && peer.cancellations.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_EVIDENCE"] != nil))
    @MainActor func isolatedHomeWindows() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_HOME_EVIDENCE"])
        try #require(path.hasPrefix("/") && !CloudPreviewData.isPreview)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // SwiftUI may not have created an accessibility tree when this
        // isolated process has not previously presented a timeline.
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let correctionsOnly = ProcessInfo.processInfo.environment["AIDES_HOME_SCOPE_WINDOWS"] == "1"
        if !correctionsOnly { checkOrdinarySelection() }
        let suite = "home-preview-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        // Lazy SwiftUI children may resolve strings outside the current Task.
        // Set only the volatile argument domain of this isolated test process.
        let args = UserDefaults.standard
        let old = args.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { args.setVolatileDomain(old, forName: UserDefaults.argumentDomain) }
        try await DesktopLocalization.$shared.withValue(localization) {
            for sample in Sample.allCases {
                let replay = ProcessInfo.processInfo.environment["AIDES_HOME_WINDOW_REPLAY"] != nil
                guard replay == sample.usesReplay, !correctionsOnly || sample.correction else { continue }
                let language: AppLanguage = sample.english ? .english : .simplifiedChinese
                var domain = old
                domain["aides.language"] = language.rawValue
                args.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
                localization.language = language
                defaults.set(sample.theme.rawValue, forKey: DesktopTheme.preferenceKey)
                defaults.set(sample.dark ? "dark" : "light", forKey: "aides.appearance")
                defaults.set(sample.compact ? 20 : 13, forKey: DesktopTypography.uiKey)
                defaults.set(sample.compact ? 28 : 16, forKey: DesktopTypography.contentKey)
                try await capture(sample, in: directory, defaults: defaults)
            }
            if !correctionsOnly { try await checkChatRoundTrip(defaults) }
        }
    }

    @MainActor @Observable fileprivate final class Route {
        var overview = false
        var draft = ""
        let reading = HomeAgentReading()
    }

    private struct RoundTrip: View {
        @Bindable var route: Route
        let workspace: Workspace
        let chat: Chat

        var body: some View {
            if route.overview {
                HomeAgentPage(workspace: workspace, reading: route.reading, covered: false,
                              settings: {}, open: { _, _ in })
            } else {
                ChatView(workspace: workspace, chat: chat, draft: $route.draft,
                         draftAttachments: .constant([]), composition: nil)
                    .id(chat.id)
                    .environment(\.homeChatPosition, route.reading.ordinaryPosition(for: chat.id))
            }
        }
    }

    /// Exercise both real SwiftUI lifecycles. The editors and clip view are
    /// found inside this hidden host only, never on another process's screen.
    @MainActor private func checkChatRoundTrip(_ defaults: UserDefaults) async throws {
        let workspace = Workspace(preview: true)
        workspace.state = AppState()
        workspace.state.inputPolicyVersion = AppState.currentInputPolicy
        var chat = Chat(title: "Reading position", role: .task)
        let reply = (1...40).map { "Line \($0)" }.joined(separator: "\n\n")
        chat.messages = [Message("Read", role: .user), Message(reply, role: .assistant)]
        workspace.state.chats = [chat]
        workspace.home.preview(.init(workspaceID: UUID(), revision: 1))
        let route = Route()
        let page = RoundTrip(route: route, workspace: workspace, chat: chat)
            .frame(width: 860, height: 730).desktopWindowStyle().defaultAppStorage(defaults)
        let host = NSHostingView(rootView: page)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 860, height: 730),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        func timeline(_ node: NSView) -> NSScrollView? {
            if let view = node as? NSScrollView, (view.documentView?.bounds.height ?? 0) > 1_000 { return view }
            for child in node.subviews {
                if let found = timeline(child) { return found }
            }
            return nil
        }
        func settle(_ ready: () -> Bool, at site: Testing.SourceLocation = #_sourceLocation) async throws {
            for _ in 0..<45 {
                try await Task.sleep(for: .milliseconds(50))
                host.layoutSubtreeIfNeeded()
                if ready() { return }
            }
            let scroll = timeline(host)
            let clip = scroll?.contentView.bounds ?? .zero
            let height = scroll?.documentView?.bounds.height ?? 0
            try #require(ready(), "Hidden chat viewport \(clip), document height \(height), draft length \(route.draft.count)",
                         sourceLocation: site)
        }
        try await settle { composer(in: host) != nil && (timeline(host)?.contentView.bounds.minY ?? 0) > 500 }
        let range = NSRange(location: 2, length: 6)
        let draft = "My ordinary chat draft"
        do {
            let field = try #require(composer(in: host))
            try #require(window.makeFirstResponder(field))
            field.insertText(draft, replacementRange: .init(location: 0, length: 0))
            try await settle { route.draft == draft && composer(in: host)?.string == draft }
            // Inserting text can resize the composer. Until both heights
            // settle, the timeline follows the moving bottom of the reply
            // and can replace a programmatic scroll in the same layout pass.
            var previous: (document: CGFloat, clip: CGFloat)?
            var samples = 0
            try await settle {
                guard let scroll = timeline(host), let document = scroll.documentView else { return false }
                let clip = scroll.contentView.bounds
                let atEnd = clip.minY > 500 && abs(document.bounds.maxY - clip.maxY) < 2
                let stable = previous?.document == document.bounds.height && previous?.clip == clip.height
                previous = (document.bounds.height, clip.height)
                samples = atEnd && stable ? samples + 1 : 0
                return samples >= 2
            }
            let editor = try #require(composer(in: host))
            editor.setSelectedRange(range)
            let scroll = try #require(timeline(host))
            scroll.contentView.scroll(to: .init(x: 0, y: 240))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle { abs(scroll.contentView.bounds.minY - 240) < 2 }
            #expect(route.draft == draft && editor.selectedRange() == range)
        }
        route.reading.draft = "Only for Home"
        route.overview = true
        try await settle { composer(in: host)?.string == "Only for Home" && timeline(host) == nil }
        route.overview = false
        try await settle { composer(in: host)?.string == draft && timeline(host) != nil }
        try await Task.sleep(for: .milliseconds(200))
        let restored = try #require(timeline(host))
        #expect(abs(restored.contentView.bounds.minY - 240) < 2)
        #expect(composer(in: host)?.selectedRange() == range)
        #expect(route.reading.draft == "Only for Home")
        #expect(!window.isVisible && workspace.state.metrics.requests == 0)
    }

    @MainActor private func checkOrdinarySelection() {
        let place = HomeChatPosition()
        let editor = ChatComposerFocus()
        let original = ComposerTextView(usingTextLayoutManager: false)
        editor.field = original
        original.string = "Original draft"
        let range = NSRange(location: 3, length: 5)
        original.setSelectedRange(range)
        place.saveSelection(editor)
        let restored = ComposerTextView(usingTextLayoutManager: false)
        editor.field = restored
        restored.string = original.string
        place.restoreSelection(editor)
        #expect(restored.selectedRange() == range)
        place.saveSelection(editor)
        restored.string = "new"
        restored.setSelectedRange(.init(location: 0, length: 0))
        place.restoreSelection(editor)
        #expect(restored.selectedRange() == NSRange(location: 0, length: 0))
    }

    private enum Sample: String, CaseIterable {
        case overview, englishDark, compact, compactEnglish, quiet, noModel, paused, off, details, later, conversation, settings
        case settingsEnglish, compactInterrupted, compactWithdrawn, compactUpdatedTask
        case noModelChinese, noModelEnglish
        case offline, withdrawn, cited, dependency, queue, editing, history, historyChinese, many, interrupted
        case compactKeyboard, queuedMessage, compactQueuedMessage
        case updatedTask, compactTrimmed, trimmed
        case scopeChinese, scopeEnglish, deviceChinese, deviceEnglish
        case correctionChinese, correctionEnglish
        var correction: Bool { self == .correctionChinese || self == .correctionEnglish }
        var usesReplay: Bool { [.scopeChinese, .scopeEnglish, .deviceChinese, .deviceEnglish].contains(self) }
        var settingsPane: Bool { self == .settings || self == .settingsEnglish }
        var english: Bool { compact && ![.compact, .scopeChinese, .deviceChinese, .correctionChinese, .noModelChinese].contains(self) || [.englishDark, .noModel, .off, .later, .editing, .history, .dependency, .settingsEnglish].contains(self) }
        var dark: Bool { [.correctionEnglish, .scopeEnglish, .deviceEnglish, .englishDark, .compactEnglish, .quiet, .details, .later, .withdrawn, .history, .queue, .settingsEnglish, .compactWithdrawn, .compactKeyboard].contains(self) }
        var compact: Bool { correction || usesReplay || [.compact, .compactEnglish, .compactInterrupted, .compactWithdrawn, .compactUpdatedTask, .compactKeyboard, .compactQueuedMessage, .compactTrimmed, .noModelChinese, .noModelEnglish].contains(self) }
        var sourceWithdrawn: Bool { self == .withdrawn || self == .compactWithdrawn }
        var theme: DesktopTheme {
            switch self {
            case .compact, .compactEnglish, .compactKeyboard, .later: .study
            case .englishDark, .paused, .noModel, .conversation: .blueprint
            default: .sunlitIsle
            }
        }
    }

    @MainActor private func capture(_ sample: Sample, in directory: URL, defaults: UserDefaults) async throws {
        let workspace = Workspace(preview: true)
        try #require(workspace.isPreview)
        workspace.state = AppState()
        workspace.state.inputPolicyVersion = AppState.currentInputPolicy
        let model = ModelProfile(name: "Workspace MLX", kind: .mlx, endpoint: "", model: "test", downloadAvailable: true)
        let reading = HomeAgentReading()
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 8)
        if sample.settingsPane || sample.usesReplay || sample.correction {
            let studio = PairedDevice(name: "Studio")
            let laptop = PairedDevice(name: "MacBook")
            workspace.previewConnection(.init(mode: .remote("https://home.example.invalid")))
            workspace.state.devices = [studio, laptop]
            workspace.deviceID = laptop.id
            workspace.files.board.host = studio.id
            #expect(HomeAgentCopy.hostName(in: workspace) == (sample.english ? "Studio (another Mac)" : "Studio（另一台 Mac）"))
        }
        let area = Area(name: sample.english ? "Studio" : "工作", icon: .paintbrush, sortOrder: 0)
        let chat = Chat(title: sample.english ? "Review slides for the design presentation" : "答辩演示稿导出", role: .task, areaID: area.id)
        let home = Chat(title: sample.english ? "Plan the week" : "规划这一周", role: .task)
        if sample != .quiet {
            workspace.state.areas = [area]
            workspace.state.chats = [home, chat]
        }
        let withoutModel = [.noModel, .noModelChinese, .noModelEnglish].contains(sample)
        if sample.settingsPane || sample == .noModelChinese || sample == .noModelEnglish {
            snapshot.scopeQueryVersion = 1
        }
        if !withoutModel && sample != .settingsEnglish && !sample.usesReplay {
            workspace.state.models = [model]
            snapshot.settings.modelID = model.id
            snapshot.modelAvailable = true
        }
        let start = try #require(Calendar.current.nextDate(after: .now, matching: .init(hour: 15, minute: 0), matchingPolicy: .nextTime))
        var linked = HomeAgentItem(id: "linked", version: "revision-a", kind: .meeting)
        linked.areaID = area.id
        linked.chatID = chat.id
        linked.eventDate = start
        linked.previousEventDate = start.addingTimeInterval(7200)
        linked.expiresAt = .now.addingTimeInterval(290)
        var grouped = HomeAgentItem(id: "shared", version: "revision-b", kind: .connection)
        grouped.count = 3
        grouped.sourceNames = sample.english ? ["Import invoices", "Update forecast", "Weekly summary"] : ["发票归档", "更新预算", "每周汇总"]
        var waiting = HomeAgentItem(id: "waiting", version: "revision-c", kind: .waiting)
        waiting.chatID = home.id
        waiting.isRead = true
        snapshot.items = [linked, grouped, waiting]
        switch sample {
        case .correctionChinese, .correctionEnglish:
            var thread = HomeAgentConversation()
            let question = sample.english ? "Which “Export” tasks from my laptop are queued?" : "从笔记本发起的「导出」任务，哪些还在排队？"
            let answer = sample.english ? "I couldn’t identify the origin device. Reply with its full name to keep the other filters."
                : "还没确认发起设备。请回复完整设备名，我会保留其余条件。"
            thread.turns = [
                .init(question: question, answer: sample.english ? "Which device did you submit the queued tasks from? Just reply with its full name." : "这些排队任务从哪台设备发起？只需回复完整设备名。"),
                .init(question: question, answer: answer)
            ]
            snapshot.conversations = [thread]
            snapshot.items = []
            snapshot.scopeCorrections = [thread.id: .init(
                title: sample.english ? "Export" : "导出", statuses: [.queued],
                devices: workspace.state.devices.map { .init(id: $0.id, name: $0.name) },
                initial: .init(revision: snapshot.revision, turn: 1, origin: .pending, target: .unrestricted)
            )]
            reading.select(thread)
            reading.draft = sample.english ? "And tomorrow?" : "明天呢？"
            reading.scroll.wrappedValue.scrollTo(edge: .bottom)
        case .scopeChinese, .scopeEnglish, .deviceChinese, .deviceEnglish:
            // Keep the synthetic host's turn verbatim. Translate its one
            // citation to the isolated preview's existing source identity.
            let url = directory.appending(path: sample.rawValue + ".json")
            var turn = try JSONDecoder().decode(HomeAgentConversation.Turn.self, from: Data(contentsOf: url))
            let coverage = sample == .scopeChinese || sample == .scopeEnglish
            try #require((turn.tasks?.count ?? 0) == (coverage ? 1 : 0))
            if let source = turn.tasks?.first {
                let message = Message(chat.title, role: .user)
                workspace.state.chats[1].messages = [message]
                let task = RunSummary(title: message.text, chatID: chat.id, inputMessageID: message.id)
                workspace.state.tasks = [task]
                turn.tasks = [.init(chatID: chat.id, taskID: task.id, messageID: message.id, version: source.version)]
            }
            var thread = HomeAgentConversation()
            thread.turns = [turn]
            snapshot.conversations = [thread]
            snapshot.items = []
            reading.select(thread)
        case .quiet: snapshot.items = []
        case .paused, .settingsEnglish:
            snapshot.items = []
            snapshot.settings.pausedUntil = Date.now.addingTimeInterval(3600)
            if sample == .settingsEnglish { snapshot.settings.muted = [.connection] }
        case .off:
            snapshot.items = []
            snapshot.settings.enabled = false
        case .details:
            linked.isRead = true
            snapshot.items = [linked, grouped, waiting]
            reading.expanded = .init(linked)
        case .later:
            linked.snoozedUntil = Date.now.addingTimeInterval(120)
            grouped.followUntil = Date.now.addingTimeInterval(86400)
            snapshot.items = [grouped, waiting]
            snapshot.snoozed = [linked]
            reading.managing = true
        case .offline:
            reading.draft = "等主机恢复后，我想再核对一下。"
        case .withdrawn, .compactWithdrawn:
            reading.reply(to: linked, in: snapshot)
        case .editing:
            snapshot.items = []
        case .interrupted, .compactInterrupted:
            waiting.interrupted = true
            snapshot.items = [waiting]
            reading.expanded = .init(waiting)
        case .queuedMessage, .compactQueuedMessage:
            let first = Message("Prepare a weekly summary", role: .user)
            let pending = Message("Use the latest confirmed figures", role: .user)
            workspace.state.chats[0].messages = [first, pending]
            var head = RunSummary(title: home.title, chatID: home.id, inputMessageID: first.id)
            head.status = .waiting
            let queued = RunSummary(title: home.title, chatID: home.id, inputMessageID: pending.id)
            workspace.state.tasks = [head, queued]
            workspace.state.supportsChatFollowUps = true
            workspace.state.chatFollowUps = [.init(id: pending.id, chatID: home.id, taskID: head.id,
                originMessageID: first.id, attemptID: UUID(), mode: .queue, text: pending.text,
                sequence: 1, status: .queued, queuedTaskID: queued.id)]
            waiting.taskID = head.id
            waiting.queuedMessageID = pending.id
            waiting.blockedCount = 1
            #expect(waiting.queuedSource(in: workspace.state) == pending.id)
            snapshot.items = [waiting]
            reading.expanded = .init(waiting)
        case .queue:
            waiting.blockedCount = 2
            snapshot.items = [waiting]
        case .dependency:
            var change = HomeAgentItem(id: "transfer", version: "paused", kind: .dependency)
            change.chatID = home.id
            change.sourceNames = ["Weekly summary"]
            snapshot.items = [change]
            reading.expanded = .init(change)
        case .many:
            var approval = HomeAgentItem(id: "approval", version: "pending", kind: .approval)
            approval.areaID = area.id
            var automation = HomeAgentItem(id: "automation", version: "failed", kind: .automation)
            automation.areaID = area.id
            snapshot.items += [approval, automation]
        case .history, .historyChinese:
            reading.reply(to: linked, in: snapshot)
            reading.draft = sample.english ? "Is there time to update the presentation?" : "还来得及更新演示稿吗？"
            reading.overview()
            reading.history = true
            var prior = HomeAgentConversation()
            prior.turns = [.init(question: sample.english ? "What’s still waiting for me?" : "还有什么需要我处理？",
                                 answer: sample.english ? "One approval." : "还有一项审批。")]
            snapshot.conversations = [prior]
            snapshot.items = []
        case .cited, .updatedTask, .compactUpdatedTask:
            let message = Message(sample.english ? "Prepare slides" : "准备演示材料", role: .user)
            workspace.state.chats[1].messages = [message]
            let task = RunSummary(title: message.text, chatID: chat.id, inputMessageID: message.id)
            workspace.state.tasks = [task]
            var thread = HomeAgentConversation()
            var turn = HomeAgentConversation.Turn(question: sample.english ? "What’s pending?" : "还有哪些任务？",
                                                  answer: sample.english ? "The slides need your approval." : "演示稿导出还在等你确认。")
            turn.tasks = [.init(chatID: chat.id, taskID: task.id, messageID: message.id, version: "queued")]
            if sample != .cited { turn.updatedTaskIDs = [task.id] }
            thread.turns = [turn]
            snapshot.conversations = [thread]
            reading.select(thread)
            if sample != .cited { reading.draft = sample.english ? "What changed?" : "现在进度如何？" }
        case .compactTrimmed, .trimmed:
            var thread = HomeAgentConversation()
            var turn = HomeAgentConversation.Turn(question: sample.english ? "What is 14 plus 26?" : "14 加 26 是多少？",
                                                  answer: "40")
            turn.omittedHistory = true
            thread.turns = [turn]
            snapshot.conversations = [thread]
            reading.select(thread)
        case .conversation:
            var thread = HomeAgentConversation()
            thread.itemID = linked.id
            thread.itemVersion = linked.version
            thread.turns = [.init(question: "为什么现在提醒我？", answer: linked.explanation)]
            snapshot.conversations = [thread]
            reading.select(thread)
        default: break
        }
        workspace.home.preview(snapshot)
        if sample == .queuedMessage {
            try await verifyQueuePresentation(waiting, workspace: workspace, defaults: defaults)
        }
        if sample == .offline { workspace.connectionError = "Offline" }
        let size = sample.compact ? CGSize(width: 820, height: 522) : CGSize(width: 1230, height: 800)
        let scene = WorkspaceView(canvasWorkspace: workspace, updates: DesktopUpdates(), location: .home,
                                  page: .homeAgent, settings: sample.settingsPane ? .homeAgent : nil,
                                  search: false, home: reading)
        let root = scene.frame(width: size.width, height: size.height)
            .desktopWindowStyle().defaultAppStorage(defaults)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(45))
        }
        if [.overview, .englishDark, .compact, .compactEnglish].contains(sample) {
            let editor = try #require(composer(in: host))
            #expect(editor.placeholder == (sample.english ? "Ask the local model…" : "向本地模型提问…"))
        }
        if sample == .editing || sample.sourceWithdrawn {
            let editor = try #require(composer(in: host))
            try #require(window.makeFirstResponder(editor))
            let draft = sample == .editing ? "What changed while I was away?" :
                sample.english ? "Can this wait?" : "这个事项还能等一会儿吗？"
            editor.insertText(draft, replacementRange: .init(location: 0, length: 0))
            let selection = NSRange(location: 2, length: 3)
            editor.setSelectedRange(selection)
            try await Task.sleep(for: .milliseconds(80))
            let before = editor.convert(NSPoint.zero, to: nil)
            snapshot.items = sample == .editing ? [linked, grouped] : []
            workspace.home.preview(snapshot)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let after = editor.convert(NSPoint.zero, to: nil)
            #expect(abs(before.y - after.y) < 2)
            #expect(composer(in: host) === editor)
            #expect(window.firstResponder === editor)
            #expect(editor.selectedRange() == selection)
            #expect(editor.string == draft)
            #expect(reading.draft == draft)
            if sample.sourceWithdrawn {
                #expect(reading.question(in: snapshot) == nil)
                if sample == .compactWithdrawn {
                    editor.insertText("Could", replacementRange: .init(location: 0, length: 3))
                    #expect(reading.draft == "Could this wait?")
                    #expect(reading.question(in: snapshot) == nil)
                    #expect(reading.savedDrafts == [reading.target])
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(80))
                }
            }
        }
        if sample == .compactKeyboard { try await tabToNextItem(in: host, window: window) }
        func save(_ name: String) throws {
            try #require(!window.isVisible && host.bounds.size == size)
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            try data.write(to: directory.appending(path: name + ".png"), options: .atomic)
        }
        try save(sample.rawValue)
        if withoutModel {
            let editor = try #require(composer(in: host))
            #expect(editor.placeholder == (sample.english ? "Choose a model to ask a question…" : "选择模型后提问…"))
            #expect(hasControl("home-agent-tasks", in: host) == (sample != .noModel))
            let draft = sample.english ? "Unsent note" : "尚未发送的草稿"
            reading.draft = draft
            reading.reply(to: linked, in: snapshot)
            try await Task.sleep(for: .milliseconds(260))
            host.layoutSubtreeIfNeeded()
            let itemEditor = try #require(composer(in: host))
            #expect(itemEditor.placeholder == (sample.english ? "Check this item’s status…" : "核对当前事项的状态…"))
            #expect(!hasControl("home-agent-tasks", in: host))
            try save(sample.rawValue + "-item")
            reading.overview()
            #expect(reading.draft == draft)
        }
        if sample.correction {
            let scope = try #require(reading.scopeCorrection(in: snapshot))
            let thread = try #require(reading.target.conversation)
            let editor = try #require(composer(in: host))
            try #require(window.makeFirstResponder(editor))
            let text = reading.draft
            let range = NSRange(location: 0, length: 2)
            editor.setSelectedRange(range)
            #expect(reading.scopeEdit == nil)
            #expect(hasControl("home-agent-adjust-scope", in: host))
            #expect(!hasControl("home-agent-scope-origin", in: host))
            for adjusted in [false, true] {
                var edit = scope.initial
                if adjusted {
                    let studio = try #require(scope.devices.first)
                    edit.origin = .unrestricted
                    edit.target = .device(studio.id)
                }
                reading.scopeEdit = edit
                try await Task.sleep(for: .milliseconds(165))
                host.layoutSubtreeIfNeeded()
                #expect(workspace.home.canRequery(edit, conversationID: thread, workspaceID: snapshot.workspaceID) == adjusted)
                #expect(hasControl("home-agent-scope-origin", in: host))
                #expect(hasControl("home-agent-scope-target", in: host))
                #expect(hasControl("home-agent-requery", in: host))
                #expect(editor === composer(in: host) && window.firstResponder === editor)
                #expect(reading.draft == text && editor.string == text && editor.selectedRange() == range)
                try save(sample.rawValue + (adjusted ? "Adjusted" : "Expanded"))
            }
            // A renamed alias can invalidate this form without changing the
            // workspace revision or removing the current correction offer.
            var renamed = scope.initial
            renamed.devicesVersion = "renamed"
            snapshot.scopeCorrections = [thread: .init(title: scope.title, statuses: scope.statuses,
                                                       devices: scope.devices, initial: renamed)]
            workspace.home.preview(snapshot)
            try await Task.sleep(for: .milliseconds(135))
            host.layoutSubtreeIfNeeded()
            #expect(hasControl("home-agent-adjust-scope", in: host))
            #expect(!hasControl("home-agent-scope-origin", in: host))
            #expect(reading.scopeEdit == nil && reading.draft == text)
            snapshot.scopeCorrections = nil
            workspace.home.preview(snapshot)
            try await Task.sleep(for: .milliseconds(135))
            host.layoutSubtreeIfNeeded()
            #expect(!hasControl("home-agent-adjust-scope", in: host))
            #expect(reading.scopeEdit == nil && reading.draft == text)
            snapshot.scopeCorrections = [thread: scope]
            try await checkScopeKeys(snapshot, draft: text, defaults: defaults)
        }
        if sample == .queuedMessage || sample == .compactQueuedMessage {
            #expect(hasControl("home-agent-queued", in: host))
            reading.expanded = nil
            try await Task.sleep(for: .milliseconds(125))
            host.layoutSubtreeIfNeeded()
            #expect(hasControl("home-agent-queued", in: host))
            #expect(hasControl("home-agent-open", in: host))
            try save(sample.rawValue + "Collapsed")
        } else if sample == .queue {
            #expect(!hasControl("home-agent-queued", in: host))
        }
        let showsTask = sample == .scopeEnglish || sample == .scopeChinese
        if sample.settingsPane || showsTask {
            // Restrict the scroll to the active form or answer. The sidebar,
            // composer and background inbox must keep their positions.
            func body(in view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, scroll.contentView.bounds.width > 420,
                   (scroll.documentView?.bounds.height ?? 0) > scroll.contentView.bounds.height + 20 { return scroll }
                for child in view.subviews {
                    if let found = body(in: child) { return found }
                }
                return nil
            }
            let scroll = try #require(body(in: host))
            let document = try #require(scroll.documentView)
            let clip = scroll.contentView
            if showsTask {
                let offset = min(document.bounds.maxY - clip.bounds.height, clip.bounds.height * 0.88)
                clip.scroll(to: .init(x: 0, y: offset))
                scroll.reflectScrolledClipView(clip)
                try await Task.sleep(for: .milliseconds(140))
                host.layoutSubtreeIfNeeded()
                #expect(abs(clip.bounds.minY - offset) < 2)
                try save(sample.rawValue + "Task")
            }
            clip.scroll(to: .init(x: 0, y: document.bounds.maxY - clip.bounds.height))
            scroll.reflectScrolledClipView(clip)
            try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded()
            #expect(clip.bounds.minY > 0 && abs(document.bounds.maxY - clip.bounds.maxY) < 2)
            if showsTask { #expect(hasControl("home-agent-task-source", in: host)) }
            try save(sample.rawValue + "Lower")
        }
    }

    /// Keep the shipping picker's nonactivating child invisible and unable
    /// to intercept pointer events. The parent is never brought on screen.
    private final class ScopeKeyPanel: NSPanel {
        weak var optionsPanel: NSWindow?

        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            // AppKit orders a parent in with a presented child, even when
            // both have zero alpha. Keep the real picker panel detached.
            child.alphaValue = 0
            child.ignoresMouseEvents = true
            optionsPanel = child
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_TASK_LIST_WINDOWS"] == "1"))
    @MainActor func isolatedHomeTaskListWindows() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_HOME_EVIDENCE"])
        try #require(path.hasPrefix("/") && !CloudPreviewData.isPreview)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let suite = "home-list-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(20, forKey: DesktopTypography.uiKey)
        defaults.set(26, forKey: DesktopTypography.contentKey)
        let localization = DesktopLocalization(preferences: defaults)
        let args = UserDefaults.standard
        let old = args.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { args.setVolatileDomain(old, forName: UserDefaults.argumentDomain) }
        try await DesktopLocalization.$shared.withValue(localization) {
            for english in [false, true] {
                let language: AppLanguage = english ? .english : .simplifiedChinese
                var domain = old
                domain["aides.language"] = language.rawValue
                args.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
                localization.language = language
                defaults.set(english ? "dark" : "light", forKey: "aides.appearance")
                try await checkTaskList(english: english, in: directory, defaults: defaults)
            }
        }
    }

    @MainActor private func checkTaskList(english: Bool, in directory: URL, defaults: UserDefaults) async throws {
        let workspace = Workspace(preview: true)
        try #require(workspace.isPreview)
        workspace.state = AppState()
        workspace.state.inputPolicyVersion = AppState.currentInputPolicy
        let reading = HomeAgentReading()
        let draft = english ? "A note for tomorrow" : "明天的备忘"
        reading.draft = draft
        let language = english ? "en" : "zh"
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 8)
        var requests = [HomeAgentAction]()
        var settingsOpens = 0
        let api = HomeAgentAPI(fetch: { snapshot }, action: { action in
            requests.append(action)
            let id = try #require(action.conversationID)
            try #require(action.action == .ask && action.language == language)
            if let text = action.question {
                try #require(action.scopeQuery == nil && action.scopeEdit == nil)
                var reply = HomeAgentConversation(id: id)
                reply.itemID = action.itemID
                reply.itemVersion = action.version
                reply.turns = [.init(question: text, answer: english ? "Reviewed" : "已核对")]
                snapshot.conversations.append(reply)
                return snapshot
            }
            let next = !snapshot.conversations.isEmpty
            let expected: HomeScopeQuery = next ? .more(turn: 0, revision: 9) : .start(status: .queued, revision: 8)
            try #require(action.scopeQuery == expected)
            var thread = snapshot.conversations.first ?? HomeAgentConversation(id: id)
            try #require(thread.id == id)
            let question = next ? (english ? "View next page" : "查看下一页")
                : (english ? "View queued tasks" : "查看排队中的任务")
            let answer = next ? (english ? "3. Review the outline" : "3. 复核提纲")
                : (english ? "1. Compare estimates\n2. Check dates" : "1. 比较报价\n2. 核对日期")
            var turn = HomeAgentConversation.Turn(question: question, answer: answer)
            turn.scopeQuery = expected
            thread.turns.append(turn)
            snapshot = HomeAgentSnapshot(workspaceID: snapshot.workspaceID, revision: snapshot.revision + 1)
            snapshot.scopeQueryVersion = 1
            snapshot.conversations = [thread]
            if !next { snapshot.nextScopeTurns = [id: 0] }
            return snapshot
        }, claim: { _ in throw CancellationError() }, inputCurrent: { [weak workspace] in
            workspace?.acceptsCurrentInput == true
        })
        workspace.home.connect(workspaceID: snapshot.workspaceID, deviceID: UUID(), revision: 8, api: api, notices: .disabled)
        defer { workspace.home.disconnect() }
        await workspace.home.refresh()
        let page = HomeAgentPage(workspace: workspace, reading: reading, covered: false,
                                 settings: { settingsOpens += 1 }, open: { _, _ in })
            .frame(width: 540, height: 522).desktopWindowStyle().defaultAppStorage(defaults)
        let host = NSHostingView(rootView: page)
        let panel = ScopeKeyPanel(contentRect: .init(x: 0, y: 0, width: 540, height: 522),
                                  styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.contentView = host
        defer {
            panel.optionsPanel?.orderOut(nil)
            panel.makeFirstResponder(nil)
            panel.close()
        }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(170))
            host.layoutSubtreeIfNeeded()
        }
        func save(_ state: String, view: NSView) throws {
            try #require(!panel.isVisible && view.window?.alphaValue == 0)
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let bytes = try #require(image.representation(using: .png, properties: [:]))
            try bytes.write(to: directory.appending(path: "\(language)-task-list-\(state).png"), options: .atomic)
        }
        func menu(in view: NSView) -> DesktopActionMenuAnchor? {
            if let anchor = view as? DesktopActionMenuAnchor { return anchor }
            for child in view.subviews {
                if let found = menu(in: child) { return found }
            }
            return nil
        }
        func transcriptFrame(in view: NSView) -> NSRect? {
            if let scroll = view as? NSScrollView, scroll.contentView.bounds.width > 420,
               scroll.contentView.bounds.height > 100 {
                return panel.convertToScreen(scroll.convert(scroll.bounds, to: nil))
            }
            for child in view.subviews {
                if let frame = transcriptFrame(in: child) { return frame }
            }
            return nil
        }
        func pressReturn() async throws {
            let field = try #require(composer(in: host))
            try #require(panel.makeFirstResponder(field))
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await settle()
        }
        workspace.state.inputPolicyVersion = nil
        try await settle()
        #expect(!hasControl("home-agent-tasks", in: host))
        #expect(hasControl("home-agent-input-policy", in: host))
        let editor = try #require(composer(in: host))
        try #require(panel.makeFirstResponder(editor))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await settle()
        #expect(requests.isEmpty && reading.draft == draft && editor.string == draft)
        try save("legacy", view: host)
        workspace.state.inputPolicyVersion = AppState.currentInputPolicy
        snapshot.scopeQueryVersion = 1
        await workspace.home.refresh()
        try await settle()
        #expect(!hasControl("home-agent-input-policy", in: host))
        try save("start", view: host)
        #expect(hasControl("home-agent-send", in: host, enabled: false))
        _ = hasControl("home-agent-send", in: host, press: true)
        try await pressReturn()
        #expect(requests.isEmpty && reading.draft == draft && editor.string == draft)
        try #require(hasControl("home-agent-choose-model", in: host, press: true))
        try await settle()
        #expect(settingsOpens == 1 && requests.isEmpty && reading.draft == draft)
        let anchor = try #require(menu(in: host))
        anchor.open(fromKeyboard: true)
        let popup = try #require(anchor.popup)
        popup.orderOut(nil)
        try await settle()
        try #require(popup.ignoresMouseEvents && !popup.isVisible && popup.selection.ordered.count == 3)
        try save("choices", view: try #require(popup.contentView))
        #expect(requests.isEmpty && reading.draft == draft)
        popup.selection.move(forward: true, edge: true)
        popup.selection.confirm()
        try await settle()
        try #require(requests.count == 1 && reading.target.conversation == requests.first?.conversationID)
        // A status list has a conversation, but no item is attached to an ordinary question.
        #expect(composer(in: host)?.placeholder == (english ? "Choose a model to ask a question…" : "选择模型后提问…"))
        let followUp = english ? "My unsent reply" : "还没发的追问"
        reading.draft = followUp
        try await settle()
        #expect(hasControl("home-agent-send", in: host, enabled: false))
        try await pressReturn()
        #expect(requests.count == 1 && reading.draft == followUp)
        try save("first", view: host)
        let transcript = try #require(transcriptFrame(in: host))
        let editorFrame = try #require(composer(in: host))
        let bottom = panel.convertToScreen(editorFrame.convert(editorFrame.bounds, to: nil)).maxY
        let available = NSRect(x: transcript.minX, y: bottom, width: transcript.width, height: transcript.minY - bottom)
            .insetBy(dx: -1, dy: -1)
        #expect(hasControl("home-agent-tasks-more", in: host, inside: available))
        try await settle()
        try await settle()
        try save("first-settled", view: host)
        #expect(hasControl("home-agent-tasks-more", in: host, inside: available))
        try #require(hasControl("home-agent-tasks-more", in: host, press: true))
        try await settle()
        try #require(requests.count == 2 && !hasControl("home-agent-tasks-more", in: host))
        #expect(reading.draft == followUp && composer(in: host)?.string == followUp)
        try save("last", view: host)
        reading.overview()
        try await settle()
        #expect(reading.draft == draft && composer(in: host)?.string == draft)
        #expect(requests.count == 2)

        // Restoring an answerer must not send a draft. Menu version and
        // proactive suggestions are independent of ordinary questions.
        snapshot.scopeQueryVersion = nil
        snapshot.settings.pausedUntil = Date.now.addingTimeInterval(3600)
        snapshot.settings.modelID = UUID()
        await workspace.home.refresh()
        try await settle()
        #expect(hasControl("home-agent-send", in: host, enabled: false))
        try await pressReturn()
        #expect(requests.count == 2 && reading.draft == draft)
        snapshot.modelAvailable = true
        await workspace.home.refresh()
        try await settle()
        try #require(hasControl("home-agent-send", in: host, enabled: true))
        // Change the projection between handling Return and the asynchronous
        // POST. Neither the refresh shell nor the lost model may consume text.
        let ready = try #require(composer(in: host))
        try #require(panel.makeFirstResponder(ready))
        ready.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try #require(reading.sending)
        var changed = HomeAgentSnapshot(workspaceID: snapshot.workspaceID, revision: snapshot.revision + 1)
        changed.settings = snapshot.settings
        changed.conversations = snapshot.conversations
        snapshot = changed
        workspace.home.observe(changed.revision)
        try #require(workspace.home.isRechecking)
        try await settle()
        #expect(!reading.sending && !workspace.home.isRechecking && requests.count == 2)
        #expect(hasControl("home-agent-send", in: host, enabled: false))
        snapshot.modelAvailable = true
        await workspace.home.refresh()
        try await settle()
        try #require(hasControl("home-agent-send", in: host, enabled: true))
        #expect(requests.count == 2 && reading.draft == draft && composer(in: host)?.string == draft)
        try save("restored", view: host)
        if english {
            try await pressReturn()
        } else {
            try #require(hasControl("home-agent-send", in: host, press: true))
            try await settle()
        }
        try #require(requests.count == 3)
        #expect(requests[2].question == draft && requests[2].itemID == nil && requests[2].version == nil)
        reading.overview()
        try await settle()
        #expect(reading.draft.isEmpty)

        // A valid item supplies status even without a model. A withdrawn
        // binding never becomes a general question on model recovery.
        panel.makeFirstResponder(nil)
        var item = HomeAgentItem(id: "item", version: "first", kind: .waiting)
        item.isRead = true
        snapshot.settings.pausedUntil = nil
        snapshot.modelAvailable = false
        snapshot.items = [item]
        await workspace.home.refresh()
        try await settle()
        if hasControl("home-agent-reveal-updates", in: host) {
            try #require(hasControl("home-agent-reveal-updates", in: host, press: true))
            try await settle()
        }
        try save("item", view: host)
        try #require(hasControl("home-agent-reply", in: host, press: true))
        try await settle()
        let itemDraft = english ? "What is the status?" : "现在进展如何？"
        reading.draft = itemDraft
        try await settle()
        try #require(hasControl("home-agent-send", in: host, enabled: true))
        try save("item-ready", view: host)
        try await pressReturn()
        try #require(requests.count == 4)
        #expect(requests[3].question == itemDraft && requests[3].itemID == item.id && requests[3].version == item.version)
        reading.draft = followUp
        snapshot.modelAvailable = true
        snapshot.items = []
        await workspace.home.refresh()
        try await settle()
        #expect(hasControl("home-agent-send", in: host, enabled: false))
        try await pressReturn()
        #expect(requests.count == 4 && reading.draft == followUp)
    }

    @MainActor private func checkScopeKeys(_ snapshot: HomeAgentSnapshot, draft: String,
                                            defaults: UserDefaults) async throws {
        let workspace = Workspace(preview: true)
        workspace.state.inputPolicyVersion = AppState.currentInputPolicy
        let thread = try #require(snapshot.conversations.first)
        let scope = try #require(snapshot.activeCorrection(thread.id))
        let firstDevice = try #require(scope.devices.first)
        var requests = [HomeAgentAction]()
        // A failed retry lets the same real form handle Escape. Record every
        // request, including any accidental send from the ordinary input.
        let api = HomeAgentAPI(fetch: { snapshot }, action: { request in
            requests.append(request)
            throw ServerError.invalidResponse
        }, claim: { _ in throw CancellationError() })
        workspace.home.connect(workspaceID: snapshot.workspaceID, deviceID: UUID(), revision: snapshot.revision,
                               api: api, notices: .disabled)
        defer { workspace.home.disconnect() }
        await workspace.home.refresh()
        let reading = HomeAgentReading()
        reading.select(thread)
        reading.draft = draft
        reading.scopeEdit = scope.initial
        reading.scroll.wrappedValue.scrollTo(edge: .bottom)
        let page = HomeAgentPage(workspace: workspace, reading: reading, covered: false,
                                 settings: {}, open: { _, _ in })
            .frame(width: 540, height: 522).desktopWindowStyle().defaultAppStorage(defaults)
        let host = NSHostingView(rootView: page)
        let panel = ScopeKeyPanel(contentRect: .init(x: 0, y: 0, width: 540, height: 522),
                                  styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.contentView = host
        defer {
            panel.optionsPanel?.orderOut(nil)
            panel.makeFirstResponder(nil)
            panel.close()
        }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(110))
            host.layoutSubtreeIfNeeded()
        }
        func picker(_ id: String, in view: NSView) -> DesktopPickerTrigger? {
            if let trigger = view as? DesktopPickerTrigger, trigger.accessibilityIdentifier() == id { return trigger }
            for child in view.subviews {
                if let trigger = picker(id, in: child) { return trigger }
            }
            return nil
        }
        try await settle()
        let origin = try #require(picker("home-agent-scope-origin", in: host))
        let target = try #require(picker("home-agent-scope-target", in: host))
        let editor = try #require(composer(in: host))
        func key(_ code: UInt16, _ text: String, at site: Testing.SourceLocation = #_sourceLocation) throws {
            try #require(!panel.isVisible && panel.alphaValue == 0 && panel.ignoresMouseEvents, sourceLocation: site)
            try #require(panel.firstResponder !== editor, sourceLocation: site)
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            panel.sendEvent(event)
            if let options = panel.optionsPanel {
                options.orderOut(nil)
                try #require(!options.isVisible && options.alphaValue == 0 && options.ignoresMouseEvents, sourceLocation: site)
            }
            try #require(!panel.isVisible, sourceLocation: site)
        }
        panel.recalculateKeyViewLoop()
        try #require(panel.makeFirstResponder(origin))
        #expect(origin.accessibilityValue() as? String == L10n.text("Choose…"))
        try key(36, "\r")
        try #require(origin.isAccessibilityExpanded())
        try key(53, "\u{1B}")
        #expect(!origin.isAccessibilityExpanded() && reading.scopeEdit == scope.initial)
        try key(36, "\r")
        try key(36, "\r")
        try await settle()
        var edit = scope.initial
        edit.origin = .device(firstDevice.id)
        try #require(reading.scopeEdit == edit)
        #expect(requests.isEmpty && editor.string == draft)
        try key(48, "\t")
        try #require(panel.firstResponder === target)
        try key(48, "\t")
        try await settle()
        try key(36, "\r")
        try await settle()
        try #require(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.action == .ask && request.scopeEdit == edit && request.question == nil)
        #expect(request.conversationID == thread.id && reading.failure != nil)
        #expect(reading.scopeEdit == edit && reading.draft == draft)
        try #require(panel.makeFirstResponder(origin))
        try key(53, "\u{1B}")
        try await settle()
        #expect(reading.scopeEdit == nil && reading.target.conversation == thread.id)
        #expect(editor.string == draft && reading.draft == draft && requests.count == 1)
    }

    /// The queued input is deliberately absent from the timeline. Verify
    /// the separate receipt view actually opens, without pressing Withdraw.
    @MainActor private func verifyQueuePresentation(_ item: HomeAgentItem, workspace: Workspace,
                                                     defaults: UserDefaults) async throws {
        let chat = try #require(item.chatID)
        let message = try #require(item.queuedMessageID)
        let review = HomeAgentReview()
        review.requestQueue(item)
        let root = ChatFollowUpReceipts(workspace: workspace, chatID: chat)
            .environment(\.homeReview, review).frame(width: 640, height: 250)
            .desktopWindowStyle().defaultAppStorage(defaults)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 250),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        func showsReceipt() -> Bool {
            hasControl("chat-follow-up-withdraw-" + message.uuidString, in: host)
        }
        for _ in 0..<24 {
            try await Task.sleep(for: .milliseconds(40))
            host.layoutSubtreeIfNeeded()
            if showsReceipt() { break }
        }
        #expect(showsReceipt())
        #expect(review.queueTarget(in: workspace, chat: chat) == nil)
        #expect(workspace.state.chatFollowUps.first?.status == .queued)
    }

    @MainActor private func hasControl(_ identifier: String, in host: NSView, press: Bool = false,
                                       label: String? = nil, inside: NSRect? = nil, enabled: Bool? = nil) -> Bool {
        if let window = host.window {
            var windows: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
        }
        var pending = [host as AnyObject]
        var seen = Set<ObjectIdentifier>()
        while let element = pending.popLast(), seen.count < 1_000 {
            guard seen.insert(ObjectIdentifier(element)).inserted else { continue }
            if element.accessibilityIdentifier?() == identifier {
                if let enabled, element.isAccessibilityEnabled?() != enabled { continue }
                if let inside {
                    guard let frame = element.accessibilityFrame?(), !frame.isEmpty, inside.contains(frame) else { continue }
                }
                if let label {
                    let labels = [element.accessibilityLabel?(), element.accessibilityTitle?(),
                                  (element.accessibilityValue?() as Any?) as? String].compactMap { $0 }
                    return labels.contains(label)
                }
                if !press || element.accessibilityPerformPress?() == true { return true }
            }
            pending += (element.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return false
    }

    /// Move through the actual AppKit key loop, with no global events, system
    /// preferences, window ordering or simulated screen-reader privileges.
    @MainActor private func tabToNextItem(in host: NSView, window: NSWindow) async throws {
        var anchors: [DesktopActionMenuAnchor] = []
        func find(_ view: NSView) {
            if let anchor = view as? DesktopActionMenuAnchor,
               (anchor.enclosingScrollView?.bounds.width ?? 0) > 420 { anchors.append(anchor) }
            for child in view.subviews { find(child) }
        }
        find(host)
        try #require(anchors.count == 6)
        let scroll = try #require(anchors.first?.enclosingScrollView)
        let clip = scroll.contentView
        anchors.sort {
            let a = $0.convert($0.bounds, to: nil), b = $1.convert($1.bounds, to: nil)
            return abs(a.midY - b.midY) > 4 ? a.midY > b.midY : a.midX < b.midX
        }
        let start = clip.bounds.minY
        window.recalculateKeyViewLoop()
        try #require(window.makeFirstResponder(anchors[1]))
        for _ in 0..<14 {
            window.selectNextKeyView(nil)
            try await Task.sleep(for: .milliseconds(45))
            host.layoutSubtreeIfNeeded()
            if window.firstResponder === anchors[2] { break }
        }
        #expect(window.firstResponder === anchors[2])
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        #expect(clip.bounds.minY > start)
        for button in anchors[2...3] {
            let frame = button.convert(button.bounds, to: clip)
            #expect(frame.minY >= clip.bounds.minY && frame.maxY <= clip.bounds.maxY - 23,
                    "Focused actions \(frame) should stay above the compact reading edge \(clip.bounds)")
        }
    }

    @MainActor private func composer(in view: NSView) -> ComposerTextView? {
        if let field = view as? ComposerTextView { return field }
        for child in view.subviews {
            if let found = composer(in: child) { return found }
        }
        return nil
    }
}
#endif
