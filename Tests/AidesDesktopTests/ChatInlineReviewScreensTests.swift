#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Opt-in, process-local snapshots. The picker and the source bar run
/// their normal SwiftUI tasks. No socket, model, or global input is used.
@MainActor @Suite(.serialized)
struct ChatInlineReviewScreensTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_INLINE_REVIEW_SCREENS"]?.isEmpty == false))
    func reviewAndReturnToDraft() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_INLINE_REVIEW_SCREENS"])
        try await render(path, history: false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_INTERVAL_RENDER"]?.isEmpty == false))
    func reviewEarlierExchange() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_INTERVAL_RENDER"])
        try #require(!FileManager.default.fileExists(atPath: path))
        try await render(path, history: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_LOCAL_LOOKUP_WINDOWS"] == "1"))
    func localLookupForOneMessage() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_LOCAL_LOOKUP_SCREENS"])
        try #require(!FileManager.default.fileExists(atPath: path))
        try await render(path, history: false, local: true)
    }

    private func render(_ path: String, history: Bool, local: Bool = false) async throws {
        try #require(path.hasPrefix("/"))
        InlineReviewTransport.ranges = history
        defer { InlineReviewTransport.ranges = false }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        _ = NSApplication.shared
        let application = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }

        let defaults = UserDefaults.standard, key = UserDefaults.argumentDomain
        let prior = defaults.volatileDomain(forName: key)
        defer { defaults.setVolatileDomain(prior, forName: key) }
        for language in [AppLanguage.simplifiedChinese, .english] {
            var domain = prior
            domain["aides.language"] = language.rawValue
            defaults.setVolatileDomain(domain, forName: key)
            let name = "synthetic.inline-review." + UUID().uuidString
            let preferences = try #require(UserDefaults(suiteName: name))
            defer { preferences.removePersistentDomain(forName: name) }
            let localization = DesktopLocalization(preferences: preferences)
            localization.language = language
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.protocolClasses = [InlineReviewTransport.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }

            try await DesktopLocalization.$shared.withValue(localization) {
                try await ServerClient.$testSession.withValue(session) {
                    try await capture(folder, zh: language == .simplifiedChinese, preferences: preferences,
                                      history: history, local: local)
                }
            }
        }
    }

    private func capture(_ folder: URL, zh: Bool, preferences: UserDefaults, history: Bool, local: Bool) async throws {
        var state = AppState()
        let model: ModelProfile
        if local {
            state.inputPolicyVersion = AppState.currentInputPolicy
            state.supportsLocalSolo = true
            model = ModelProfile(name: "Synthetic MLX", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
            state.models = [model]
        } else {
            let connection = CloudPreviewData.save(.chatGPTSubscription, to: &state)
            let enabled = state.enableCloudConnection(connection)
            try #require(enabled)
            model = try #require(state.chatModels.first { $0.connectionID == connection })
        }
        var room = Chat(title: zh ? "交货核对" : "Delivery dates", role: .task)
        if history {
            room.messages = [
                Message(zh ? "先说包装。" : "Start with packaging.", role: .user),
                Message(zh ? "纸盒。" : "Cartons.", role: .assistant),
                Message(zh ? "有哪两个日期？" : "Which two dates?", role: .user),
                Message(zh ? "周二或周六。" : "Tuesday or Saturday.", role: .assistant),
                Message(zh ? "选第二个。" : "Choose the second.", role: .user),
                Message(zh ? "记下了。" : "Noted.", role: .assistant),
                Message(zh ? "先撤回刚才的决定。" : "Withdraw my latest decision.", role: .user),
                Message(zh ? "待确认。" : "Pending.", role: .assistant),
            ]
        }
        room.modelID = model.id
        let chat = room
        state.chats = [chat]
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        // Loopback preserves the fixture session in independent SwiftUI
        // tasks. The test protocol intercepts every request to this URL.
        let peer = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:54731"),
                                    credential: .init(token: "synthetic", deviceID: UUID()))
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        try workspace.activateLoopbackPeer(.init(state: state, cursor: cursor, progress: []), using: peer, local: local)
        workspace.files.stop()
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        workspace.chatRoutesSeen[chat.id] = target.route
        var initial = target.initialSelection(7)
        if local {
            try #require(workspace.isLocalMode && workspace.acceptsCurrentInput && target.route.kind == .mlx)
            try #require(workspace.turnSelections[chat.id] == nil)
        } else {
            initial.lookup = true
            workspace.turnSelections[chat.id] = initial
        }
        let draft = zh ? "请核对两份清单里的交货日期。" : "Check the delivery dates on both lists."
        let recipient = local
            ? ccText("Local model on ", "本地模型运行于") + ModelHost.label(workspace) + " " + model.name
            : ccText("Cloud recipient ", "云端接收方 ") + model.name + "\n" + state.billingLabel(for: model)
        let priorPosts = InlineReviewTransport.messagePosts
        let priorLoads = InlineReviewTransport.optionRequests
        var choice = ChatInlineSubagentChoice()
        var confirmations = 0
        let picker = ChatContextPicker(workspace: workspace, chat: chat, model: model, target: target,
            consume: { _ in Issue.record("This draft contains no mentions.") },
            previewChecks: { selection, options in
                ChatSharedSubagentReview(original: draft, target: target, approval: workspace.submissionApproval(for: chat),
                    selection: selection, options: options, recipient: recipient,
                    localHost: workspace.isLocalMode, protection: .init())
            },
            confirmChecks: { shown, current in
                confirmations += 1
                choice.confirm(shown, current: current)
            })

        let type = DesktopTypography(ui: DesktopTypography.uiRange.upperBound,
                                     content: DesktopTypography.contentRange.upperBound)
        let scheme: ColorScheme = zh ? .light : .dark
        let prefix = zh ? "zh-light" : "en-dark"
        @MainActor func styled(_ content: some View, _ height: CGFloat) -> AnyView {
            AnyView(content.frame(width: 390, height: height)
                .background(DesktopSurface.content(in: scheme))
                .desktopColors().defaultAppStorage(preferences)
                .environment(\.desktopTypography, type)
                .environment(\.colorScheme, scheme)
                .environment(\.locale, L10n.locale)
                .font(type.uiFont(.body)))
        }
        let host = NSHostingView(rootView: styled(picker, 780))
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 390, height: 780),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.appearance = NSAppearance(named: zh ? .aqua : .darkAqua)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.close() }

        @MainActor func node(_ identifier: String) -> AnyObject? {
            let app = AXUIElementCreateApplication(getpid())
            var windows: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 24, y: 24)))
            var seen = Set<ObjectIdentifier>(), pending: [AnyObject] = [host]
            while let item = pending.popLast(), seen.count < 1800 {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                // SwiftUI can propagate a disclosure identifier to its
                // descendants. Locate its action by the visible label too.
                if history, identifier == "chat-interval-prepend" || identifier == "chat-interval-append" {
                    let title = identifier == "chat-interval-prepend"
                        ? ccText("Include previous exchange", "加入上一轮")
                        : ccText("Include next exchange", "加入下一轮")
                    if item.accessibilityLabel?() == title || item.accessibilityTitle?() == title { return item }
                }
                if item.accessibilityIdentifier?() == identifier { return item }
                pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return nil
        }

        @MainActor func settle(at location: Testing.SourceLocation = #_sourceLocation,
                               _ ready: @MainActor () -> Bool) async throws {
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(50))
                host.layoutSubtreeIfNeeded()
                if ready() { return }
            }
            try #require(ready(), sourceLocation: location)
        }

        // Only scroll the form inside the synthetic panel. The action bar
        // stays fixed and is included in both picker captures.
        @MainActor func scroll(_ fraction: CGFloat, anchor: String? = nil, top: CGFloat = 0) {
            var pending: [NSView] = [host], views = [NSScrollView]()
            while let item = pending.popLast() {
                if let scroll = item as? NSScrollView { views.append(scroll) }
                pending += item.subviews
            }
            let scroll = views.max {
                ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0)
            }
            guard let scroll, let document = scroll.documentView else { return }
            let clip = scroll.contentView
            let distance = max(0, document.bounds.height - clip.bounds.height)
            var offset = fraction * distance
            if let anchor, let frame = node(anchor)?.accessibilityFrame?(), !frame.isEmpty {
                let box = document.convert(panel.convertFromScreen(frame), from: nil)
                if box.intersects(document.bounds) && document.isFlipped { offset = box.minY - top }
            }
            offset = min(distance, max(0, offset))
            clip.scroll(to: CGPoint(x: 0, y: document.isFlipped ? offset : distance - offset))
            scroll.reflectScrolledClipView(clip)
        }

        @MainActor func snapshot(_ suffix: String) async throws {
            try await Task.sleep(for: .milliseconds(180))
            host.layoutSubtreeIfNeeded()
            try #require(abs(host.bounds.width - 390) < 0.5)
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: folder.appending(path: "\(prefix)-\(suffix).png"), options: .atomic)
        }

        try await settle { InlineReviewTransport.optionRequests > priorLoads && node("chat-context-use-once")?.isAccessibilityEnabled?() == true }
        if history {
            let loaded = InlineReviewTransport.optionRequests
            let baseline = ChatReviewBaseline(initial)
            let enter = try #require(node("chat-select-interval"))
            scroll(0.34, anchor: "chat-select-interval", top: 90)
            try await snapshot("choice")
            try #require(enter.accessibilityPerformPress?() == true)
            try await settle { node("chat-interval-start") != nil }
            func findInput(in view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.isEditable { return field }
                for child in view.subviews {
                    if let field = findInput(in: child) { return field }
                }
                return nil
            }
            let search = try #require(findInput(in: host))
            try #require(panel.makeFirstResponder(search))
            let editor = try #require(search.currentEditor() as? NSTextView)
            let query = zh ? "记下" : "Noted"
            editor.insertText(query, replacementRange: editor.selectedRange())
            try await settle { search.stringValue == query }
            try await Task.sleep(for: .milliseconds(150))
            let start = try #require(node("chat-interval-start") as? DesktopPickerTrigger)
            try #require(start.accessibilityPerformPress())
            let popup = try #require(panel.childWindows?.first as? DesktopPickerPanel)
            let rows = try #require(popup.contentView?.accessibilityChildren() as? [DesktopPickerButton])
            #expect(!rows.contains { $0.accessibilityLabel()?.contains("1.") == true })
            let answer = try #require(rows.first { $0.accessibilityLabel()?.contains("3.") == true })
            #expect(answer.accessibilityLabel()?.contains(query) == true)
            try #require(answer.accessibilityPerformPress())
            try await settle { node("chat-interval-previous") != nil }
            scroll(0.45, anchor: "chat-interval-previous", top: 400)
            let prior = try #require(node("chat-interval-previous"))
            try #require(prior.accessibilityPerformPress?() == true)
            try await settle { node("chat-interval-prepend") != nil }
            #expect((start.accessibilityValue() as? String)?.contains("3.") == true)
            #expect(node("chat-context-use-once")?.isAccessibilityEnabled?() != true)
            try await snapshot("previous")
            let add = try #require(node("chat-interval-prepend"))
            try #require(add.accessibilityPerformPress?() == true)
            try await settle { (start.accessibilityValue() as? String)?.contains("2.") == true }
            try await settle { (node("chat-interval-count") as? DesktopPickerTrigger)?.accessibilityValue() as? String == "2" }
            #expect(InlineReviewTransport.optionRequests == loaded && InlineReviewTransport.messagePosts == priorPosts)
            try await snapshot("previous-added")
            let next = try #require(node("chat-interval-next"))
            try #require(next.accessibilityPerformPress?() == true)
            try await settle { node("chat-interval-append") != nil }
            #expect((node("chat-interval-count") as? DesktopPickerTrigger)?.accessibilityValue() as? String == "2")
            // AX publishes the new row before the disclosure animation
            // finishes. Move the action into view after layout settles.
            try await Task.sleep(for: .milliseconds(520))
            host.layoutSubtreeIfNeeded()
            scroll(0.87, anchor: "chat-interval-append", top: 468)
            try await snapshot("next")
            let append = try #require(node("chat-interval-append"))
            try #require(append.accessibilityPerformPress?() == true)
            try await settle { ((node("chat-interval-count") as? DesktopPickerTrigger)?.accessibilityValue() as? String) == "3" }
            try await snapshot("included")
            #expect(node("chat-interval-confirm-start") == nil)
            if node("chat-interval-prepend") == nil {
                let openPrevious = try #require(node("chat-interval-previous"))
                try #require(openPrevious.accessibilityPerformPress?() == true)
                try await settle { node("chat-interval-prepend") != nil }
            }
            let bringFirst = try #require(node("chat-interval-prepend"))
            try #require(bringFirst.accessibilityPerformPress?() == true)
            let startChoice = "chat-interval-confirm-start"
            try await settle { node(startChoice) != nil }
            try await settle { (node("chat-interval-count") as? DesktopPickerTrigger)?.accessibilityValue() as? String == "4" }
            scroll(0.55, anchor: startChoice, top: 355)
            func selectedStart() -> Bool? {
                guard let element = node(startChoice) else { return nil }
                if let button = element as? NSButton { return button.state == .on }
                return ((element.accessibilityValue?() as Any?) as? NSNumber)?.boolValue
            }
            try #require(selectedStart() == false)
            try await snapshot("start-off")
            _ = node(startChoice)?.accessibilityPerformPress?()
            try await settle { selectedStart() == true }
            try await snapshot("start-on")
            _ = node(startChoice)?.accessibilityPerformPress?()
            try await settle { selectedStart() == false }
            #expect(InlineReviewTransport.optionRequests == loaded && InlineReviewTransport.messagePosts == priorPosts)
            let cancel = try #require(node("chat-interval-cancel"))
            try #require(cancel.accessibilityPerformPress?() == true)
            try await settle { node("chat-select-interval") != nil }
            #expect(baseline.matches(workspace.turnSelections[chat.id]))
            #expect(InlineReviewTransport.optionRequests == loaded)
            #expect(InlineReviewTransport.messagePosts == priorPosts && confirmations == 0)
            return
        }
        scroll(0.77, anchor: "chat-context-subagents", top: 30)
        try await settle { node("chat-context-subagents") != nil }
        func selected(_ identifier: String = "chat-context-subagents") -> Bool? {
            guard let element = node(identifier) else { return nil }
            if let control = element as? NSSwitch { return control.state == .on }
            if let button = element as? NSButton { return button.state == .on }
            return ((element.accessibilityValue?() as Any?) as? NSNumber)?.boolValue
        }
        let label = zh ? "仅本次允许按整条分工" : "Allow full-message sharing"
        func showingConsent() -> Bool {
            guard let action = node("chat-context-use-once") else { return false }
            return action.accessibilityLabel?() == label || action.accessibilityTitle?() == label
        }
        if local {
            let lookup = "chat-context-lookup", team = "chat-context-subagents"
            @MainActor func verify(_ allowed: Bool, _ delegated: Bool, at location: Testing.SourceLocation = #_sourceLocation) async throws {
                try await settle(at: location) {
                    selected(lookup) == allowed && selected(team) == delegated &&
                        node(lookup)?.isAccessibilityEnabled?() == true &&
                        node(team)?.isAccessibilityEnabled?() == allowed && showingConsent() == delegated &&
                        (node("chat-context-shared-draft") != nil) == delegated
                }
                #expect(workspace.turnSelections[chat.id] == nil && !choice.active && confirmations == 0)
                #expect(InlineReviewTransport.messagePosts == priorPosts)
            }
            @MainActor func toggle(_ id: String) throws {
                let control = try #require(node(id))
                try #require(control.isAccessibilityEnabled?() == true)
                // The live states below also cover switches that report a false AX return value.
                _ = control.accessibilityPerformPress?()
            }
            scroll(0.55, anchor: lookup, top: 32)
            try await verify(false, false)
            _ = node(team)?.accessibilityPerformPress?()
            try await snapshot("lookup-default")
            try await verify(false, false)
            try toggle(lookup)
            try await verify(true, false)
            try await snapshot("lookup-only")
            try toggle(team)
            try await verify(true, true)
            scroll(0.55, anchor: lookup, top: 32)
            try await snapshot("lookup-team")
            try toggle(team)
            try await verify(true, false)
            try await snapshot("lookup-team-off")
            try toggle(team)
            try await verify(true, true)
            try toggle(lookup)
            try await verify(false, false)
            try await snapshot("lookup-reset")
            try toggle(lookup)
            try await verify(true, false)
            let confirm = try #require(node("chat-context-use-once"))
            let once = L10n.text("Use once")
            #expect(confirm.accessibilityLabel?() == once || confirm.accessibilityTitle?() == once)
            try #require(confirm.accessibilityPerformPress?() == true)
            try await settle { workspace.turnSelections[chat.id]?.lookup == true }
            var expected = target.initialSelection(7)
            expected.lookup = true
            #expect(ChatReviewBaseline(expected).matches(workspace.turnSelections[chat.id]))
            #expect(workspace.turnSelections.count == 1 && !choice.active && confirmations == 0)
        } else {
            try #require(selected() == false && !showingConsent())
            for enabled in [true, false, true] {
                let toggle = try #require(node("chat-context-subagents"))
                try #require(toggle.isAccessibilityEnabled?() == true)
                // An NSSwitch can deliver the event and return false. Verify the
                // live control after re-rendering as well as the current action.
                _ = toggle.accessibilityPerformPress?()
                try await settle {
                    selected() == enabled && showingConsent() == enabled &&
                        (node("chat-context-shared-draft") != nil) == enabled
                }
                #expect(!choice.active && confirmations == 0 && InlineReviewTransport.messagePosts == priorPosts)
            }
            try await Task.sleep(for: .milliseconds(550))
            let action = try #require(node("chat-context-use-once"))
            #expect(action.accessibilityLabel?() == label || action.accessibilityTitle?() == label)
            #expect(!choice.active && confirmations == 0)
            #expect(workspace.turnSelections[chat.id]?.subagents != true)
            scroll(0.56, anchor: "chat-context-subagents", top: 14)
            try await snapshot("scope")
            try #require(selected() == true && showingConsent())
            scroll(0.91, anchor: "chat-context-shared-text", top: 290)
            try await snapshot("preview")
            try #require(selected() == true && showingConsent())
            let confirm = try #require(node("chat-context-use-once"))
            try #require(confirm.accessibilityPerformPress?() == true)
            try await settle { confirmations == 1 && choice.active }
        }
        let staged = try #require(workspace.turnSelections[chat.id])
        #expect((staged.subagents == true) == !local && staged.lookup)
        #expect(staged.sharedSubagentInput == nil && staged.delivery == nil)
        #expect(InlineReviewTransport.messagePosts == priorPosts)

        // Mount the actual toolbar and text field in their composer card.
        // No production Send button is present in this fixture.
        let sources = ChatTurnSources(), editor = ChatComposerFocus()
        var reopened = false
        let card = ChatComposerCard(focused: false) {
            ChatTurnBar(workspace: workspace, chat: chat, target: target, sources: sources, editor: editor,
                        document: .constant(nil), sharedConfirmed: choice.active) { _ in
                reopened = true
                choice.clear()
            }
            ChatComposerInput(text: .constant(draft), placeholder: "", fontSize: type.contentSize,
                              send: { Issue.record("Review must not send.") }, focus: editor, sources: sources,
                              presentSelection: nil)
                .frame(height: 140)
        }
        host.rootView = styled(card, 340)
        panel.setContentSize(CGSize(width: 390, height: 340))
        if local {
            let summary = "chat-local-lookup-review"
            try await settle { sources.loaded == target && node(summary) != nil && editor.field?.string == draft }
            #expect(node("chat-shared-checks-allowed") == nil && node("chat-subagent-review") == nil)
            try await snapshot("lookup-returned")
            let again = try #require(node(summary))
            try #require(again.accessibilityPerformPress?() == true)
            try await settle { reopened }
            #expect(ChatReviewBaseline(staged).matches(workspace.turnSelections[chat.id]))
            #expect(!choice.active && confirmations == 0 && editor.field?.string == draft)
            #expect(InlineReviewTransport.messagePosts == priorPosts && workspace.state.chats.first?.messages.isEmpty == true)
            return
        }
        try await settle { sources.loaded == target && node("chat-shared-checks-allowed") != nil && editor.field?.string == draft }
        let live = choice.stillValid(target: target, localHost: workspace.isLocalMode, original: draft,
            recipient: recipient, approval: workspace.submissionApproval(for: chat), selection: staged, options: sources.options)
        try #require(live)
        try await snapshot("returned")
        let edited = choice.stillValid(target: target, localHost: workspace.isLocalMode, original: draft + "!",
            recipient: recipient, approval: workspace.submissionApproval(for: chat), selection: staged, options: sources.options)
        #expect(!edited)
        let again = try #require(node("chat-subagent-review"))
        try #require(again.accessibilityPerformPress?() == true)
        try await settle { reopened }
        #expect(!choice.active && confirmations == 1 && editor.field?.string == draft)
        #expect(InlineReviewTransport.messagePosts == priorPosts && workspace.state.chats.first?.messages.isEmpty == true)
    }
}

/// The session installs this protocol first for every URL. Unrelated
/// long-polls remain pending until fixture teardown, without forwarding.
private final class InlineReviewTransport: URLProtocol, @unchecked Sendable {
    @MainActor static var ranges = false
    @MainActor static var optionRequests = 0
    @MainActor static var messagePosts = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private struct Delivery: Sendable {
        let owner: InlineReviewTransport
        @MainActor func run() { owner.deliver() }
    }

    override func startLoading() {
        let delivery = Delivery(owner: self)
        Task { @MainActor in delivery.run() }
    }

    @MainActor private func deliver() {
        guard let url = request.url, url.host == "127.0.0.1", url.port == 54731 else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        if request.httpMethod == "POST", url.path.hasPrefix("/api/v1/chats") || url.path.hasPrefix("/api/v1/threads") {
            Self.messagePosts += 1
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        guard request.httpMethod == "POST", url.path == "/api/v1/context/options" else { return }
        Self.optionRequests += 1
        var options = ContextOptions(revision: 7, items: [], supportsMessageOnly: true)
        if Self.ranges {
            options.supportsReviewedInterval = true
            options.supportsShortInterval = true
            options.supportsConfirmedStart = true
        }
        options.subagentVersion = 1
        options.sharedSubagentVersion = 1
        options.comparisonVersion = ComparisonDelivery.reviewVersion
        guard let data = try? AppJSON.encoder().encode(options),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
