#if DEBUG
import AidesCore
import AppKit
import Darwin
import Testing
@testable import AidesDesktop

/// Run alone, with the same isolated HOME and output convention as
/// LanguageWindowTests. Require both the sheet completion marker and the
/// passing test result. Only this process's synthetic views are captured.
@MainActor
struct ChatContextDocumentWindowTests {
    @Test(.enabled(if: chatSourceSheetTestEnabled && ProcessInfo.processInfo.environment["AIDES_LANGUAGE_WINDOWS"] != nil))
    func contextDocumentInChatOptions() async throws {
        let env = ProcessInfo.processInfo.environment
        let home = try #require(env["HOME"])
        let output = try #require(env["AIDES_LANGUAGE_WINDOWS"])
        try #require(env["CFFIXED_USER_HOME"] == home && home.hasPrefix("/private/tmp/aides-language-windows-home."))
        try #require((home as NSString).deletingLastPathComponent == "/private/tmp")
        let path = try #require(realpath(NSHomeDirectory(), nil))
        defer { free(path) }
        try #require(String(cString: path) == home && env["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        try #require(output.hasPrefix("/") && !FileManager.default.fileExists(atPath: output))
        let root = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let domain = try #require(DesktopLocalization.isolatedWindowDomain)
        let defaults = try #require(DesktopLocalization.isolatedWindowPreferences)
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("dark", forKey: "aides.appearance")
        defaults.set(20, forKey: DesktopTypography.uiKey)
        defaults.set(20, forKey: DesktopTypography.contentKey)
        try await withChatSheetRunLoop {
            for tag in ["en", "zh-Hans", "ar", "fr", "es", "ja", "zh-Hant"] {
                let language = try #require(AppLanguage(rawValue: tag))
                DesktopLocalization.shared.language = language
                let directory = root.appending(path: tag)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                try await exercise(language, defaults: defaults, directory: directory)
            }
        }
    }

    private func exercise(_ language: AppLanguage, defaults: UserDefaults, directory: URL) async throws {
        let peer = DocumentWindowPeer()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.protocolClasses = [DocumentWindowTransport.self]
        let transport = URLSession(configuration: configuration)
        try #require(DocumentWindowTransport.peer == nil)
        DocumentWindowTransport.peer = peer
        defer {
            transport.invalidateAndCancel()
            DocumentWindowTransport.peer = nil
        }
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        try await workspace.withTestTransport(transport) {
            let client = try ServerClient(endpoint: ServerEndpoint(DocumentWindowPeer.endpoint),
                credential: .init(token: "synthetic", deviceID: peer.device))
            try workspace.activateLoopbackPeer(peer.bootstrap, using: client, local: false)
            workspace.files.stop()
            let room = try #require(workspace.state.chats.first)
            let host = ChatTimelineFixture(workspace: workspace, chat: room, width: 414, height: 840,
                                           windowPreferences: defaults)
            defer { host.window.close() }
            try await host.settle { host.find(ComposerTextView.self).first?.isEditable == true }
            let editor = try #require(host.find(ComposerTextView.self).first)
            try #require(host.window.makeFirstResponder(editor))
            let draft = "Keep [[1]] 75% · 草稿 / مسودة"
            let selection = (draft as NSString).range(of: "[[1]]")
            editor.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
            editor.setSelectedRange(selection)
            try await host.settle { editor.string == draft && editor.selectedRange() == selection }
            try #require(peer.requests.isEmpty)

            let sheet = try await open(host, directory: directory)
            try await verifyDocument(sheet, host: host, peer: peer, directory: directory, language: language)
            let extended = ["en", "zh-Hans", "ar"].contains(language.rawValue)
            if extended {
                try await locateFromSummary(sheet, host: host, directory: directory)
            } else {
                try await press("context-file-close", in: sheet, host: host)
            }
            try await host.settle { host.window.attachedSheet == nil && host.window.firstResponder === editor }
            try #require(editor.string == draft && editor.selectedRange() == selection)
            try #require(workspace.state.chats.first?.messages == room.messages)

            if extended {
                try await checkUnavailable(in: host, peer: peer, directory: directory)
                try await checkRefreshAndExpiry(in: host, peer: peer, directory: directory, workspace: workspace)
                try await checkEarlierReply(in: host, peer: peer, directory: directory, workspace: workspace)
                try #require(editor.string == draft && editor.selectedRange() == selection)
                let active = try await open(host)
                try await host.settle { contents(active).contains(peer.summary) }
                let reset = workspace.workspaceResetRevision
                peer.status = 401
                try await press("context-file-refresh", in: active, host: host)
                try await host.settle {
                    workspace.workspaceResetRevision > reset && workspace.deviceID == nil &&
                        !workspace.isConnected && host.window.attachedSheet == nil
                }
                try #require(peer.requests.last == peer.call(peer.current))
                try #require(!contents(host.window).contains(peer.summary))
            }
            print("Context document • \(language.rawValue) • \(peer.requests.count) reads")
        }
        try #require(peer.unexpected.isEmpty, "Unexpected requests: \(peer.unexpected)")
    }

    private func verifyDocument(_ sheet: NSWindow, host: ChatTimelineFixture,
                                peer: DocumentWindowPeer, directory: URL, language: AppLanguage) async throws {
        let markers = peer.markers
        var expected = [[String: String]]()
        func verify(_ page: [String: String], _ shown: [String], _ file: String? = nil,
                    at location: Testing.SourceLocation = #_sourceLocation) async throws {
            expected.append(page)
            try await host.settle(sourceLocation: location) {
                let text = contents(sheet)
                return markers.allSatisfy { text.contains($0) == shown.contains($0) }
            }
            try #require(peer.requests == expected, sourceLocation: location)
            try #require(control("context-file-close", in: sheet) != nil)
            try #require(control("context-file-refresh", in: sheet) != nil)
            if let file {
                try await host.settle()
                try capture(sheet, at: directory.appending(path: file + ".png"))
            }
        }
        let current = [peer.summary, peer.question.text]
        try await verify(peer.latest, current, "summary")
        try #require(contents(sheet).contains(L10n.text("Model summary")))
        try #require(contents(sheet).contains(L10n.text("Sent in this request")))
        let stamp = peer.question.createdAt.addingTimeInterval(2).formatted(
            .dateTime.year().month().day().hour().minute().second().locale(language.locale))
        try #require(contents(sheet).contains(stamp), "Missing localized request time for \(language.rawValue)")
        for pair in ["call", "page"] {
            let before = try #require(control("context-file-previous-" + pair, in: sheet)?.accessibilityFrame?())
            let after = try #require(control("context-file-next-" + pair, in: sheet)?.accessibilityFrame?())
            try #require(!before.isEmpty && !after.isEmpty)
            if language.locale.language.characterDirection == .rightToLeft {
                try #require(before.minX > after.maxX)
            } else {
                try #require(before.maxX < after.minX)
            }
        }
        try await press("context-file-originals-0", in: sheet, host: host)
        try await verify(peer.page(0, originals: true), [peer.first.text], "original")
        try #require(control("context-file-locate-0", in: sheet) != nil)
        try await press("context-file-next-page", in: sheet, host: host)
        try await verify(peer.page(1, originals: true), [peer.second.text], "correction")
        try await press("context-file-previous-page", in: sheet, host: host)
        try await verify(peer.page(0, originals: true), [peer.first.text])
        try await press("context-file-back", in: sheet, host: host)
        try await verify(peer.page(0), current)
        try await press("context-file-next-page", in: sheet, host: host)
        try await verify(peer.page(1), [peer.additional], "gap")
        try #require(contents(sheet).contains(L10n.text("Available, not sent in this request")))
        try #require(contents(sheet).contains(L10n.text("Cannot verify this section")))
        try #require(!contents(sheet).contains(L10n.text("Sent in this request. The content can’t be verified.")))
        try #require(control("context-file-locate-3", in: sheet) == nil)
        try await press("context-file-previous-page", in: sheet, host: host)
        try await verify(peer.page(0), current)
        peer.holdNext = true
        try await press("context-file-previous-call", in: sheet, host: host)
        try await waitUntilCleared(sheet, host: host, peer: peer)
        try peer.release()
        try await verify(peer.call(peer.prior), [peer.runtime, peer.actions, peer.meter], "details")
        let details = contents(sheet)
        try #require(details.contains(L10n.text("Request stage and options")))
        try #require(details.contains(L10n.text("Tools offered")))
        try #require(details.contains(L10n.text("Window and usage")))
        if ["fr", "ja", "ar"].contains(language.rawValue) {
            let clip = try await scrollToBottom(sheet, host: host)
            try await host.settle {
                let visible = sheet.convertToScreen(clip.convert(clip.bounds, to: nil))
                return nodes(sheet).contains { node in
                    guard let frame = node.accessibilityFrame?(), !frame.isEmpty, visible.contains(frame) else { return false }
                    return title(node) == peer.meter || (node.accessibilityValue?() as Any?) as? String == peer.meter
                }
            }
            try capture(sheet, at: directory.appending(path: "details-bottom.png"))
        }
        try await press("context-file-next-page", in: sheet, host: host)
        try await verify(peer.priorPage(1), [peer.result], "tools")
        let tools = contents(sheet)
        try #require(tools.contains(L10n.text("Tool result")))
        try #require(tools.contains(L10n.text("Temporary model summary")))
        try #require(tools.contains(L10n.text("Sent in this request. The content can’t be verified.")))
        try #require(control("context-file-originals-4", in: sheet) == nil)
        try await press("context-file-next-page", in: sheet, host: host)
        try await verify(peer.priorPage(2), [peer.first.text], "retained")
        try #require(!contents(sheet).contains(L10n.text("Model summary")))
        try #require(control("context-file-originals-0", in: sheet) == nil)
        try await press("context-file-next-call", in: sheet, host: host)
        try await verify(peer.call(peer.current), current)
    }

    private func scrollToBottom(_ sheet: NSWindow, host: ChatTimelineFixture) async throws -> NSClipView {
        let root = try #require(sheet.contentView)
        func reader(_ view: NSView) -> NSScrollView? {
            if let list = view as? NSScrollView, let document = list.documentView,
               document.bounds.height > list.contentView.bounds.height { return list }
            for child in view.subviews {
                if let list = reader(child) { return list }
            }
            return nil
        }
        try await host.settle { reader(root) != nil }
        let list = try #require(reader(root))
        let clip = list.contentView
        let document = try #require(list.documentView)
        let bottom = document.isFlipped ? document.bounds.height - clip.bounds.height : 0
        let start = clip.bounds.minY
        clip.scroll(to: NSPoint(x: 0, y: bottom))
        list.reflectScrolledClipView(clip)
        try await host.settle { abs(clip.bounds.minY - start) > 1 && abs(clip.bounds.minY - bottom) < 1 }
        return clip
    }

    /// The isolated ChatTimelineFixture has no workspace jump binding.
    /// Test the real link's position, keyboard activation and sheet dismissal,
    /// not scrolling in a separate workspace destination.
    private func locateFromSummary(_ sheet: NSWindow, host: ChatTimelineFixture, directory: URL) async throws {
        let root = try #require(sheet.contentView)
        let id = "context-file-locate-1"
        let clip = try await scrollToBottom(sheet, host: host)
        func visible() -> Bool {
            guard let button = control(id, in: sheet), button.isAccessibilityEnabled?() == true,
                  title(button) == L10n.text("Locate in chat"),
                  let frame = button.accessibilityFrame?(), !frame.isEmpty else { return false }
            return sheet.convertToScreen(clip.convert(clip.bounds, to: nil)).contains(frame)
        }
        try await host.settle { visible() }
        try #require(control("context-file-locate-0", in: sheet) == nil)
        try capture(sheet, at: directory.appending(path: "summary-bottom.png"))

        try #require(sheet.makeFirstResponder(nil))
        try await host.settle()
        sheet.recalculateKeyViewLoop()
        var reached = false
        var stops = [String]()
        for _ in 0..<16 {
            sheet.selectNextKeyView(nil)
            try await Task.sleep(for: .milliseconds(120))
            root.layoutSubtreeIfNeeded()
            guard let button = control(id, in: sheet), let frame = button.accessibilityFrame?() else {
                stops.append("No AX link")
                continue
            }
            if button.isAccessibilityFocused?() == true { reached = true; break }
            guard let responder = sheet.firstResponder as? NSView else {
                stops.append(sheet.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")
                continue
            }
            let rect = responder.convert(responder.bounds, to: nil)
            stops.append("\(type(of: responder)) @ \(rect.midX),\(rect.midY)")
            if sheet.convertFromScreen(frame).contains(.init(x: rect.midX, y: rect.midY)) {
                reached = true
                break
            }
        }
        if !reached {
            var stack = [root], candidates = [String]()
            while let view = stack.popLast() {
                if view.canBecomeKeyView { candidates.append(String(describing: type(of: view))) }
                stack += view.subviews
            }
            print("Context sheet key views: \(candidates), key: \(sheet.isKeyWindow), visible: \(sheet.isVisible)")
        }
        try #require(reached, "Tab did not reach the message link. Focus stops: \(stops)")
        try await host.settle { visible() }
        let space = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        sheet.sendEvent(space)
    }

    private func waitUntilCleared(_ sheet: NSWindow, host: ChatTimelineFixture, peer: DocumentWindowPeer) async throws {
        try await host.settle {
            guard peer.held != nil, control("context-file-close", in: sheet) != nil else { return false }
            let text = contents(sheet)
            return !peer.markers.contains { text.contains($0) }
        }
        try #require(control("context-file-originals-0", in: sheet) == nil)
    }

    private func cleared(_ sheet: NSWindow, peer: DocumentWindowPeer) -> Bool {
        let text = contents(sheet)
        guard !peer.markers.contains(where: { text.contains($0) }) else { return false }
        return !nodes(sheet).contains {
            let id = $0.accessibilityIdentifier?() ?? ""
            return id.hasPrefix("context-file-locate-") || id.hasPrefix("context-file-originals-")
        }
    }

    private func checkRefreshAndExpiry(in host: ChatTimelineFixture, peer: DocumentWindowPeer,
                                       directory: URL, workspace: Workspace) async throws {
        let start = peer.requests.count
        let sheet = try await open(host)
        let prior = peer.call(peer.prior), current = peer.call(peer.current)
        let original = peer.page(0, originals: true)
        var expected = [peer.latest]
        func verify(_ marker: String, at location: Testing.SourceLocation = #_sourceLocation) async throws {
            try await host.settle(sourceLocation: location) { contents(sheet).contains(marker) }
            try #require(Array(peer.requests.dropFirst(start)) == expected, sourceLocation: location)
        }
        func changed(at location: Testing.SourceLocation = #_sourceLocation) async throws {
            try await host.settle(sourceLocation: location) {
                control("context-file-changed", in: sheet) != nil && cleared(sheet, peer: peer)
            }
            try #require(Array(peer.requests.dropFirst(start)) == expected, sourceLocation: location)
        }
        try await verify(peer.summary)
        expected.append(prior)
        try await press("context-file-previous-call", in: sheet, host: host)
        try await verify(peer.meter)
        expected.append(peer.priorPage(1))
        try await press("context-file-next-page", in: sheet, host: host)
        try await verify(peer.result)

        // A workspace change and a rejected page both restart the selected
        // call at its first page. Neither may open the latest call instead.
        workspace.state.revision += 1
        try await changed()
        expected.append(prior)
        try await press("context-file-refresh", in: sheet, host: host)
        try await verify(peer.meter)
        peer.status = 409
        expected.append(peer.priorPage(1))
        try await press("context-file-next-page", in: sheet, host: host)
        try await changed()
        peer.status = 200
        expected.append(prior)
        try await press("context-file-refresh", in: sheet, host: host)
        try await verify(peer.meter)
        expected.append(current)
        try await press("context-file-next-call", in: sheet, host: host)
        try await verify(peer.summary)

        // Stay on a readable original past expiry without a tap, workspace
        // update or request. Its text and its link must both leave the AX tree.
        let revision = workspace.state.revision
        peer.lifetime = 1_200
        expected.append(original)
        try await press("context-file-originals-0", in: sheet, host: host)
        try await verify(peer.first.text)
        try #require(control("context-file-locate-0", in: sheet)?.isAccessibilityEnabled?() == true)
        try await changed()
        try #require(revision == workspace.state.revision)
        try capture(sheet, at: directory.appending(path: "expired-original.png"))
        peer.lifetime = nil
        expected.append(current)
        try await press("context-file-refresh", in: sheet, host: host)
        try await verify(peer.summary)
        try #require(control("context-file-originals-0", in: sheet) != nil)

        // Hold the *encoded* response beyond its lifetime. A client starting
        // the countdown at receipt would expose the original for another 400 ms.
        peer.holdNext = true
        peer.lifetime = 400
        expected.append(original)
        try await press("context-file-originals-0", in: sheet, host: host)
        try await waitUntilCleared(sheet, host: host, peer: peer)
        try await Task.sleep(for: .milliseconds(500))
        try #require(cleared(sheet, peer: peer))
        try #require(control("context-file-changed", in: sheet) == nil)
        try peer.release()
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            try #require(cleared(sheet, peer: peer), "Late response exposed expired text or a message link.")
            if control("context-file-changed", in: sheet) != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await changed()
        try capture(sheet, at: directory.appending(path: "expired-in-transit.png"))
        peer.lifetime = nil
        try await press("context-file-close", in: sheet, host: host)
        try await host.settle { host.window.attachedSheet == nil }
    }

    private func checkEarlierReply(in host: ChatTimelineFixture, peer: DocumentWindowPeer, directory: URL,
                                   workspace: Workspace) async throws {
        // Give the older exchange its own task. Its first call is unrelated
        // to "previous call" on the current exchange, even in the same chat.
        var earlier = RunSummary(title: "Harbor", chatID: peer.chat, modelID: peer.model.id,
                                 now: peer.first.createdAt, id: peer.second.id, inputMessageID: peer.first.id)
        earlier.status = .completed
        workspace.state.tasks.append(earlier)
        workspace.state.revision += 1
        let start = peer.requests.count
        let sheet = try await open(host)
        try await host.settle { contents(sheet).contains(peer.summary) }
        try await press("context-file-previous-reply", in: sheet, host: host)
        try await host.settle {
            let text = contents(sheet)
            return text.contains(peer.first.text) && !text.contains(peer.summary) && !text.contains(peer.question.text)
        }
        try #require(Array(peer.requests.dropFirst(start)) == [peer.latest, peer.earlierTask])
        try capture(sheet, at: directory.appending(path: "earlier-reply.png"))

        // A 200 response issued before a permission change must stay hidden.
        peer.holdNext = true
        try await press("context-file-refresh", in: sheet, host: host)
        try await waitUntilCleared(sheet, host: host, peer: peer)
        workspace.state.revision += 1
        try await host.settle { control("context-file-changed", in: sheet) != nil }
        let lease = try #require(try workspace.authenticated().requests)
        try peer.release()
        await lease.drain()
        try await host.settle()
        try #require(control("context-file-changed", in: sheet) != nil)
        try #require(!contents(sheet).contains(peer.first.text))

        // A denied retry must not silently open the more recent reply.
        peer.status = 403
        try await press("context-file-refresh", in: sheet, host: host)
        try await host.settle { control("context-file-denied", in: sheet) != nil }
        let denied = contents(sheet)
        try #require(!peer.markers.contains { denied.contains($0) })
        try #require(Array(peer.requests.dropFirst(start)) ==
                     [peer.latest, peer.earlierTask, peer.earlierRecord, peer.earlierRecord])
        try capture(sheet, at: directory.appending(path: "earlier-denied.png"))
        peer.status = 200
        try await press("context-file-next-reply", in: sheet, host: host)
        try await host.settle { contents(sheet).contains(peer.summary) }
        try #require(peer.requests.count == start + 5 && peer.requests.last == peer.latest)
        try await press("context-file-close", in: sheet, host: host)
        try await host.settle { host.window.attachedSheet == nil }
    }

    private func checkUnavailable(in host: ChatTimelineFixture, peer: DocumentWindowPeer, directory: URL) async throws {
        let markers = peer.markers + ["opaque-fixture-error"]
        for (status, label) in [(404, "unavailable"), (409, "changed"), (403, "denied"), (0, "disconnected")] {
            let prior = peer.requests.count
            peer.status = status == 404 ? 404 : 200
            let sheet = try await open(host)
            if status != 404 {
                try await host.settle { contents(sheet).contains(peer.summary) }
                peer.status = status
                try await press("context-file-refresh", in: sheet, host: host)
            }
            try await host.settle {
                guard control("context-file-" + label, in: sheet) != nil else { return false }
                let text = contents(sheet)
                return !markers.contains { text.contains($0) }
            }
            let expected = status == 404 ? [peer.latest] : [peer.latest, peer.call(peer.current)]
            try #require(Array(peer.requests.dropFirst(prior)) == expected)
            try #require(cleared(sheet, peer: peer))
            try capture(sheet, at: directory.appending(path: label + ".png"))
            let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
                characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
            sheet.sendEvent(escape)
            try await host.settle { host.window.attachedSheet == nil }
        }
        peer.status = 200
    }

    private func open(_ host: ChatTimelineFixture, directory: URL? = nil) async throws -> NSWindow {
        // SwiftUI can expose the outer chat-header identifier on the
        // trigger. Its localized AX name still identifies the real button.
        try await host.waitForElement {
            ($0.accessibilityIdentifier?() == "chat-options" || title($0) == L10n.text("Chat options")) &&
                $0.accessibilityPerformPress?() == true
        }
        func menu() -> DesktopActionMenuPanel? {
            host.window.childWindows?.compactMap { $0 as? DesktopActionMenuPanel }.first
        }
        try await host.settle { menu() != nil }
        let panel = try #require(menu())
        panel.alphaValue = 0
        func item() -> AnyObject? {
            nodes(panel).first {
                $0.accessibilityIdentifier?() == "chat-context-document" ||
                    ($0.accessibilityRole?() == .button && title($0) == L10n.text("View context…"))
            }
        }
        try await host.settle {
            let labels = nodes(panel).map { title($0) }
            return labels.contains(L10n.text("Archive chat")) && labels.contains(L10n.text("View context…")) &&
                item() != nil
        }
        if let directory { try capture(panel, at: directory.appending(path: "options.png")) }
        let target = try #require(item())
        try #require(target.accessibilityPerformPress?() == true)
        try await host.settle { menu() == nil && host.window.attachedSheet != nil }
        let sheet = try #require(host.window.attachedSheet)
        sheet.alphaValue = 0
        try await host.settle { control("context-file-close", in: sheet) != nil }
        sheet.setContentSize(.init(width: 390, height: 710))
        try await host.settle { sheet.contentView.map { abs($0.bounds.width - 390) < 1 } == true }
        return sheet
    }

    private func nodes(_ window: NSWindow) -> [AnyObject] {
        guard let view = window.contentView else { return [] }
        view.layoutSubtreeIfNeeded()
        var owned: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &owned)
        _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
        var queue: [AnyObject] = [view], result = [AnyObject]()
        var seen = Set<ObjectIdentifier>()
        while let next = queue.popLast(), seen.count < 1_000 {
            guard seen.insert(ObjectIdentifier(next)).inserted else { continue }
            result.append(next)
            queue += (next.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return result
    }

    private func title(_ node: AnyObject) -> String {
        if let text = node.accessibilityLabel?(), !text.isEmpty { return text }
        if let text = node.accessibilityTitle?(), !text.isEmpty { return text }
        if node.accessibilityRole?() == .staticText, let text: String = node.accessibilityValue?() { return text }
        return ""
    }

    private func contents(_ window: NSWindow) -> String {
        var text: [String] = []
        for node in nodes(window) {
            if let label = node.accessibilityLabel?() { text.append(label) }
            if let title = node.accessibilityTitle?() { text.append(title) }
            if let value = (node.accessibilityValue?() as Any?) as? String { text.append(value) }
        }
        return text.joined(separator: "\n")
    }

    private func control(_ id: String, in window: NSWindow) -> AnyObject? {
        nodes(window).first { $0.accessibilityIdentifier?() == id }
    }

    private func press(_ id: String, in window: NSWindow, host: ChatTimelineFixture,
                       at location: Testing.SourceLocation = #_sourceLocation) async throws {
        try await host.settle(sourceLocation: location) { control(id, in: window)?.isAccessibilityEnabled?() == true }
        let target = try #require(control(id, in: window))
        try #require(target.accessibilityPerformPress?() == true, "Couldn’t press \(id)", sourceLocation: location)
    }

    private func capture(_ window: NSWindow, at url: URL) throws {
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .withoutOverwriting)
    }
}

/// One synthetic chat with two replies and three request identities. Serve
/// only the page named in the URL, independently of the displayed selection.
@MainActor private final class DocumentWindowPeer {
    static let endpoint = "https://127.0.0.1:53427"
    let device = UUID()
    let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
    let current = UUID(), prior = UUID(), revision = UUID(), oldRevision = UUID()
    let task = UUID(), chat = UUID(), earlierCall = UUID(), earlierRevision = UUID()
    let model = ModelProfile(name: "Atlas", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
    let first = Message("Harbor review: 15:30, room A17.", role: .user, now: Date.now.addingTimeInterval(-180))
    let second = Message("Move the review to 16:00 in room B25.", role: .assistant, now: Date.now.addingTimeInterval(-170))
    let question = Message("What time is the final review?", role: .user,
                           now: Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down) - 60))
    let summary = "Harbor review moved to 16:00. Use room B25."
    let additional = "Doors open at 14:00."
    let runtime = "lookup, read, compress, restore"
    let actions = "browse, open"
    let meter = "Task: 0 prior calls. Pre-review snapshot. Elapsed 0.1s. API cost unknown, cache unknown. Frame input ~932/31744   tokens."
    let result = "Harbor schedule, version 12."
    var status = 200
    var lifetime: Int?
    var requests = [[String: String]]()
    var unexpected = [String]()
    var holdNext = false
    var held: (@MainActor () -> Void)?
    var markers: [String] { [summary, first.text, second.text, additional, question.text, runtime, actions, meter, result] }

    func release() throws {
        let resume = try #require(held)
        held = nil
        resume()
    }

    var bootstrap: SyncBootstrap {
        var state = AppState()
        state.inputPolicyVersion = AppState.currentInputPolicy
        state.models = [model]
        var room = Chat(title: "Harbor", role: .task, id: chat)
        room.modelID = model.id
        var answer = Message("16:00", role: .assistant, now: question.createdAt.addingTimeInterval(4), id: task)
        answer.turnIdentity = .init(workspaceID: cursor.workspaceID, areaID: nil, projectID: nil, chatID: chat,
            originMessageID: question.id, taskID: task, attemptID: UUID())
        room.messages = [first, second, question, answer]
        var run = RunSummary(title: "Harbor", chatID: chat, modelID: model.id,
                             now: question.createdAt, id: task, inputMessageID: question.id)
        run.status = .completed
        state.tasks = [run]
        state.chats = [room]
        return SyncBootstrap(state: state, cursor: cursor, progress: [])
    }

    var latest: [String: String] { ["task": task.uuidString] }
    var earlierTask: [String: String] { ["task": second.id.uuidString] }
    var earlierRecord: [String: String] { ["task": second.id.uuidString, "call": earlierCall.uuidString] }
    func call(_ id: UUID) -> [String: String] { ["task": task.uuidString, "call": id.uuidString] }
    func priorPage(_ number: Int) -> [String: String] {
        var query = call(prior)
        query["revision"] = oldRevision.uuidString
        query["page"] = String(number)
        return query
    }
    func page(_ page: Int, originals: Bool = false) -> [String: String] {
        var query = call(current)
        query["revision"] = revision.uuidString
        query["page"] = String(page)
        if originals { query["originals"] = "0" }
        return query
    }

    private func document(_ query: [String: String]) throws -> ChatContextDocument {
        if query == earlierTask || query == earlierRecord {
            return .init(workspaceID: cursor.workspaceID, chatID: chat, taskID: second.id, originID: first.id,
                         modelID: model.id, callID: earlierCall, revision: earlierRevision,
                         sentAt: first.createdAt.addingTimeInterval(1), ordinal: 1,
                         sections: [.init(id: 0, kind: .input, state: .retained, role: .user,
                                         messageID: first.id, date: first.createdAt, text: first.text)])
        }
        let previous = query["call"] == prior.uuidString
        let originals = query["originals"] != nil
        let page = query["page"].flatMap(Int.init) ?? 0
        let sections: [ChatContextDocument.Section]
        if query == call(prior) {
            sections = [.init(id: 0, kind: .instruction, state: .retained, text: runtime, detail: .runtime),
                        .init(id: 1, kind: .instruction, state: .retained, text: actions, detail: .toolMenu),
                        .init(id: 2, kind: .progress, state: .retained, text: meter, detail: .windowUsage)]
        } else if query == priorPage(1) {
            sections = [.init(id: 3, kind: .reference, state: .retained, text: result, detail: .toolResult),
                        .init(id: 4, kind: .progress, state: .unavailable,
                              detail: .temporarySummary, sentWhenUnavailable: true)]
        } else if query == priorPage(2) {
            sections = [.init(id: 5, kind: .history, state: .retained, role: .user, messageID: first.id,
                              date: first.createdAt, text: first.text)]
        } else if originals && (0...1).contains(page) && query == self.page(page, originals: true) {
            let source = page == 0 ? first : second
            sections = [.init(id: page, kind: .history, state: .original, role: source.role, messageID: source.id,
                              date: source.createdAt, text: source.text)]
        } else if query == latest || query == call(current) || query == self.page(0) {
            sections = [.init(id: 0, kind: .history, state: .retained, text: summary,
                              summarized: true, hasOriginals: true),
                        .init(id: 1, kind: .input, state: .retained, role: .user, messageID: question.id,
                              date: question.createdAt, text: question.text)]
        } else if query == self.page(1) {
            sections = [.init(id: 2, kind: .reference, state: .available, text: additional),
                        .init(id: 3, kind: .memory, state: .unavailable)]
        } else {
            throw ServerError.invalidResponse
        }
        return .init(workspaceID: cursor.workspaceID, chatID: chat, taskID: task, originID: question.id,
                     modelID: model.id, callID: previous ? prior : current, revision: previous ? oldRevision : revision,
                     sentAt: question.createdAt.addingTimeInterval(previous ? 1 : 2), ordinal: previous ? 1 : 2,
                     earlier: previous ? nil : prior, later: previous ? current : nil, originals: originals ? 0 : nil,
                     page: page, pageCount: previous ? 3 : 2, sections: sections, validForMilliseconds: lifetime)
    }

    func receive(_ request: URLRequest, url: URL) throws -> (Int, Data)? {
        guard url.scheme == "https", url.host == "127.0.0.1", url.port == 53427,
              request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic" else {
            throw ServerError.invalidAddress
        }
        switch url.path {
        case "/api/v1/sync/changes", "/api/v1/reply-preview":
            // Keep both ordinary long polls pending until the fixture stops.
            return nil
        case "/api/v1/context/trace/\(task)", "/api/v1/context/trace/\(second.id)":
            guard url.query == "display=citation" else { throw ServerError.invalidResponse }
            let trace = ChatCitationTrace(trace: .init(), anchors: [:])
            return (200, try AppJSON.encoder().encode(trace))
        case "/api/v1/threads/\(chat)/context-document":
            var query = [String: String]()
            for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
                guard query[item.name] == nil, let value = item.value else { throw ServerError.invalidResponse }
                query[item.name] = value
            }
            let result = try document(query)
            requests.append(query)
            if status == 0 { throw URLError(.notConnectedToInternet) }
            if status != 200 { return (status, Data(#"{"reason":"opaque-fixture-error"}"#.utf8)) }
            return (200, try AppJSON.encoder().encode(result))
        default:
            throw ServerError.invalidAddress
        }
    }
}

private final class DocumentWindowTransport: URLProtocol, @unchecked Sendable {
    @MainActor static weak var peer: DocumentWindowPeer?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private struct Delivery: Sendable {
        let transport: DocumentWindowTransport
        @MainActor func run() {
            do { try transport.deliver() }
            catch {
                if (error as? URLError)?.code != .notConnectedToInternet {
                    let request = transport.request
                    DocumentWindowTransport.peer?.unexpected.append(
                        (request.httpMethod ?? "?") + " " + (request.url?.path ?? "?"))
                }
                transport.client?.urlProtocol(transport, didFailWithError: error)
            }
        }
    }

    override func startLoading() {
        let delivery = Delivery(transport: self)
        Task { @MainActor in delivery.run() }
    }

    @MainActor private func deliver() throws {
        guard let peer = Self.peer, let url = request.url else { throw ServerError.invalidAddress }
        guard let (status, data) = try peer.receive(request, url: url) else { return }
        let headers = [ChatPresentationProtocol.header: ChatPresentationProtocol.version,
                       ChatPresentationProtocol.turnHeader: ChatPresentationProtocol.turnVersion]
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: status == 404 ? nil : headers) else { throw ServerError.invalidResponse }
        let respond: @MainActor () -> Void = { [self] in
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        if peer.holdNext && url.lastPathComponent == "context-document" {
            guard peer.held == nil else { throw ServerError.invalidResponse }
            peer.holdNext = false
            peer.held = respond
        } else {
            respond()
        }
    }
}
#endif
