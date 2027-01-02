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
            let reader = try await verifyDocument(sheet, host: host, peer: peer, directory: directory, workspace: workspace)
            let extended = ["en", "zh-Hans", "ar"].contains(language.rawValue)
            if language.rawValue == "en" {
                try await busyWorkspace(sheet, reader: reader, workspace: workspace, host: host, peer: peer)
            }
            if extended {
                try await revalidate(reader, sheet: sheet, host: host, workspace: workspace, peer: peer,
                                     directory: directory)
            }
            try await press("context-file-close", in: sheet, host: host)
            try await host.settle { host.window.attachedSheet == nil && host.window.firstResponder === editor }
            try #require(editor.string == draft && editor.selectedRange() == selection)
            try #require(workspace.state.chats.first?.messages == room.messages)
            try await host.settle { reader.string.isEmpty }

            if extended {
                try await checkReopening(in: host, peer: peer, directory: directory, workspace: workspace)
                try #require(editor.string == draft && editor.selectedRange() == selection)
                let active = try await open(host)
                try await host.settle { contents(active).contains(peer.last) }
                let reset = workspace.workspaceResetRevision
                peer.status = 401
                workspace.state.revision += 1
                try await host.settle {
                    workspace.workspaceResetRevision > reset && workspace.deviceID == nil &&
                        !workspace.isConnected && host.window.attachedSheet == nil
                }
                try #require(!contents(host.window).contains(peer.last))
            }
            print("Current context • \(language.rawValue) • \(peer.requests.count) reads")
        }
        try #require(peer.unexpected.isEmpty, "Unexpected requests: \(peer.unexpected)")
    }

    private func view(in sheet: NSWindow) -> NSTextView? {
        func find(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.accessibilityIdentifier() == "context-file-text" { return text }
            for child in view.subviews {
                if let text = find(child) { return text }
            }
            return nil
        }
        return sheet.contentView.flatMap(find)
    }

    private func verifyDocument(_ sheet: NSWindow, host: ChatTimelineFixture, peer: DocumentWindowPeer,
                                directory: URL, workspace: Workspace) async throws -> NSTextView {
        try await host.settle { view(in: sheet)?.string.contains(peer.second.text) == true }
        let reader = try #require(view(in: sheet))
        try #require(peer.requests == [peer.query(0)])
        let user = L10n.text("You"), assistant = L10n.text("Assistant"), summary = L10n.text("Model summary")
        let one = [user, peer.first.text, assistant, peer.second.text].joined(separator: "\n")
        try #require(reader.string == one)
        try #require(!reader.isEditable && reader.isSelectable)
        try #require(sheet.makeFirstResponder(reader))
        try capture(sheet, at: directory.appending(path: "pair.png"))

        // The transcript and run list do not supply the saved document. Only
        // the current host version can replace or expand an existing entry.
        let before = peer.requests.count
        peer.set(.long)
        peer.hold = 1
        workspace.state.revision += 1
        try await host.settle { peer.held != nil }
        try cleared(sheet, reader: reader, peer: peer)
        try peer.release()
        try await host.settle { reader.string.contains(peer.last) }
        let expected = [summary, peer.summary, user, peer.question.text, assistant, peer.code, user,
                        peer.repeated, assistant, peer.repeated, user, peer.longText, assistant,
                        peer.middle, user, peer.correction, assistant, peer.last].joined(separator: "\n")
        try #require(reader.string.utf8.elementsEqual(expected.utf8))
        try #require(contents(sheet).contains(expected))
        try #require(peer.requests.dropFirst(before).elementsEqual((0...2).map(peer.query)))
        let ids = nodes(sheet).compactMap { $0.accessibilityIdentifier?() }
        try #require(!ids.contains { $0.hasPrefix("context-file-") && !["context-file-close", "context-file-text"].contains($0) })
        let scroll = try #require(reader.enclosingScrollView)
        try #require(scroll.contentView.bounds.minY < 1)
        try #require(abs(reader.visibleRect.minY) < 1)
        try #require(!scroll.hasHorizontalScroller)
        try capture(sheet, at: directory.appending(path: "top.png"))

        let past = peer.question.text + "\n" + assistant + "\n" + peer.code
        let range = (expected as NSString).range(of: past)
        try #require(range.location != NSNotFound)
        try #require(sheet.makeFirstResponder(reader))
        reader.setSelectedRange(range)
        try copy(reader, matches: past)
        try await host.settle()
        try capture(sheet, at: directory.appending(path: "selected.png"))

        // Revalidating the same document must not switch text layout engines
        // or move either end of the visible cross-paragraph selection.
        let edges = [range.location, NSMaxRange(range) - 1]
        func rectangles() -> [NSRect] {
            edges.map { reader.firstRect(forCharacterRange: .init(location: $0, length: 1), actualRange: nil) }
        }
        let beforeCheck = rectangles()
        try #require(beforeCheck.allSatisfy { !$0.isEmpty })
        peer.hold = 0
        workspace.state.revision += 1
        try await host.settle { peer.held != nil }
        try cleared(sheet, reader: reader, peer: peer)
        try peer.release()
        try await host.settle { reader.selectedRange() == range }
        try #require(rectangles() == beforeCheck)
        try #require(sheet.firstResponder === reader)
        try #require(scroll.contentView.bounds.minY < 1)
        try #require(abs(reader.visibleRect.minY) < 1)
        try copy(reader, matches: past)
        try capture(sheet, at: directory.appending(path: "rechecked.png"))

        let marker = (expected as NSString).range(of: peer.seam)
        try #require(marker.location != NSNotFound)
        reader.setSelectedRange(marker)
        reader.scrollRangeToVisible(marker)
        try await host.settle { scroll.contentView.bounds.minY > 10 }
        try copy(reader, matches: peer.seam)
        try capture(sheet, at: directory.appending(path: "middle.png"))

        // Recheck the same text, then append without jumping or retaining any
        // inaccessible text during the round trip.
        for state in [DocumentWindowPeer.State.long, .append] {
            let start = peer.requests.count
            let origin = scroll.contentView.bounds.minY
            if state == .append { peer.set(state) }
            peer.hold = 0
            workspace.state.revision += 1
            try await host.settle { peer.held != nil }
            try cleared(sheet, reader: reader, peer: peer)
            try peer.release()
            try await host.settle { reader.string.contains(peer.last) }
            let cost = state == .long ? 1 : 3
            try #require(peer.requests.count == start + cost)
            try #require(reader.selectedRange() == marker)
            try #require(abs(scroll.contentView.bounds.minY - origin) < 2)
            try copy(reader, matches: peer.seam)
        }
        try #require(reader.string.hasSuffix(peer.appended))
        let end = NSRange(location: reader.string.utf16.count - 1, length: 1)
        reader.setSelectedRange(.init(location: end.location, length: 0))
        reader.scrollRangeToVisible(end)
        try await host.settle { scroll.contentView.bounds.maxY >= reader.bounds.height - 6 }
        try #require(reader.visibleRect.maxY >= reader.bounds.height - 6)
        try capture(sheet, at: directory.appending(path: "bottom.png"))
        return reader
    }

    private func copy(_ reader: NSTextView, matches value: String) throws {
        // Never alter the user's clipboard.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(reader.selectedRange().length == value.utf16.count)
        let wrote = reader.writeSelection(to: board, types: reader.writablePasteboardTypes)
        try #require(wrote)
        let text = try #require(board.string(forType: .string))
        try #require(text.utf8.elementsEqual(value.utf8))
    }

    private func cleared(_ sheet: NSWindow, reader: NSTextView, peer: DocumentWindowPeer) throws {
        try #require(reader.string.isEmpty && reader.selectedRange().length == 0)
        let text = contents(sheet)
        try #require(!peer.markers.contains { text.contains($0) })
    }

    private func busyWorkspace(_ sheet: NSWindow, reader: NSTextView, workspace: Workspace,
                               host: ChatTimelineFixture, peer: DocumentWindowPeer) async throws {
        let start = peer.requests.count
        let other = Chat(title: "Unrelated", role: .task)
        workspace.state.chats.append(other)
        peer.set(.busy)
        let clock = ContinuousClock.now
        workspace.state.revision += 1
        try await host.settle { peer.requests.count > start }
        for index in 1...3 {
            try await Task.sleep(for: .milliseconds(500))
            workspace.state.chats[1].messages.append(.init("Other \(index)", role: .user))
            workspace.state.revision += 1
        }
        try await host.settle { reader.string.contains("twelfth") }
        let calls = Array(peer.requests.dropFirst(start))
        let pages = calls.compactMap { $0["page"].flatMap(Int.init) }.filter { $0 > 0 }
        try #require(pages == Array(1...11))
        try #require(calls.filter { $0["page"] == nil }.count <= 2)
        try #require(calls.contains { $0["page"] == "0" })
        try #require(!reader.string.contains("Other"))
        print("Busy workspace: \(clock.duration(to: .now)), pages \(pages), total reads \(calls.count)")
        peer.set(.restored)
        workspace.state.revision += 1
        try await host.settle { reader.string.contains(peer.last) && !reader.string.contains("twelfth") }
    }

    private func revalidate(_ reader: NSTextView, sheet: NSWindow, host: ChatTimelineFixture,
                            workspace: Workspace, peer: DocumentWindowPeer, directory: URL) async throws {
        // The old last page is already in transit. Rechecking its revision
        // must discover the replacement and display it without a button.
        peer.set(.restored)
        peer.hold = 2
        workspace.state.revision += 1
        try await host.settle { peer.held != nil }
        try cleared(sheet, reader: reader, peer: peer)
        peer.set(.revised)
        workspace.state.revision += 1
        try peer.release()
        try await host.settle { reader.string.contains(peer.revised) }
        try #require(peer.superseded == 1)
        try #require(!reader.string.contains(peer.summary) && !reader.string.contains(peer.first.text))
        try #require(reader.selectedRange().length == 0)
        try capture(sheet, at: directory.appending(path: "revised.png"))
        peer.set(.restored)
        workspace.state.revision += 1
        try await host.settle { reader.string.contains(peer.first.text) && reader.string.contains(peer.last) }
        try #require(!reader.string.contains(peer.revised) && !reader.string.contains(peer.summary))
        try capture(sheet, at: directory.appending(path: "restored.png"))
        reader.selectAll(nil)

        // Neither a later denial nor a stale 200 can bring text back.
        peer.set(.restored)
        peer.hold = 1
        workspace.state.revision += 1
        try await host.settle { peer.held != nil }
        try cleared(sheet, reader: reader, peer: peer)
        peer.status = 403
        workspace.state.revision += 1
        try cleared(sheet, reader: reader, peer: peer)
        try peer.release()
        try await host.settle { control("context-file-denied", in: sheet) != nil }
        try cleared(sheet, reader: reader, peer: peer)
        try capture(sheet, at: directory.appending(path: "denied.png"))

        peer.status = 200
        peer.set(.empty)
        workspace.state.revision += 1
        try await host.settle { control("context-file-empty", in: sheet) != nil }
        try cleared(sheet, reader: reader, peer: peer)
        try capture(sheet, at: directory.appending(path: "empty.png"))
        for fault in DocumentWindowPeer.Fault.allCases {
            peer.set(.restored)
            peer.fault = fault
            let start = peer.requests.count
            workspace.state.revision += 1
            try await host.settle { control("context-file-" + fault.notice, in: sheet) != nil && peer.requests.count > start }
            try cleared(sheet, reader: reader, peer: peer)
            if fault == .offline || fault == .oldHost {
                try capture(sheet, at: directory.appending(path: fault.notice + ".png"))
            }
            peer.fault = nil
            if fault == .oldHost { workspace.state.revision += 1 }
            else { try await press("context-file-retry", in: sheet, host: host) }
            try await host.settle { reader.string.contains(peer.last) }
        }
    }

    private func checkReopening(in host: ChatTimelineFixture, peer: DocumentWindowPeer,
                                directory: URL, workspace: Workspace) async throws {
        let sheet = try await open(host)
        try await host.settle { contents(sheet).contains(peer.last) }
        let reader = try #require(view(in: sheet))
        try #require(reader.string.contains(peer.first.text) && !reader.string.contains(peer.revised))
        let original = reader.string
        peer.set(.restored)
        peer.hold = 1
        workspace.state.revision += 1
        try await host.settle { peer.held != nil }
        workspace.state.chats[0].modelID = nil
        workspace.state.revision += 1
        try await host.settle { host.window.attachedSheet == nil && reader.string.isEmpty }
        try peer.release()
        peer.binding = nil
        let start = peer.requests.count
        let unbound = try await open(host)
        try await host.settle { view(in: unbound)?.string.utf8.elementsEqual(original.utf8) == true }
        try #require(peer.requests.dropFirst(start).elementsEqual((0...2).map(peer.query)))
        try #require(peer.requests[start] == ["model":"none"])
        try capture(unbound, at: directory.appending(path: "unbound.png"))
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: unbound.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        unbound.sendEvent(escape)
        try await host.settle { host.window.attachedSheet == nil }
        let bound = peer.requests.count
        peer.binding = peer.model.id
        workspace.state.chats[0].modelID = peer.model.id
        workspace.state.models.removeAll()
        workspace.state.revision += 1
        try await host.settle()
        let retired = try await open(host)
        try await host.settle { view(in: retired)?.string.utf8.elementsEqual(original.utf8) == true }
        try #require(peer.requests.dropFirst(bound).elementsEqual((0...2).map(peer.query)))
        try capture(retired, at: directory.appending(path: "retired.png"))
        try await press("context-file-close", in: retired, host: host)
        try await host.settle { host.window.attachedSheet == nil }
        workspace.state.models = [peer.model]
        workspace.state.revision += 1
        try await host.settle()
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

/// The host has more saved context than the latest visible question. Expose
/// only the new GET, split a grapheme at the boundary and reject other reads.
@MainActor private final class DocumentWindowPeer {
    enum State { case pair, long, append, revised, restored, empty, busy }
    enum Fault: CaseIterable {
        case oldHost, revision, chat, workspace, model, order, role, offline, conflict
        var notice: String {
            switch self {
            case .oldHost: "unavailable"
            case .offline: "disconnected"
            default: "changed"
            }
        }
    }
    static let endpoint = "https://127.0.0.1:53427"
    let device = UUID(), task = UUID(), chat = UUID()
    let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
    let model = ModelProfile(name: "Atlas", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
    lazy var binding: UUID? = model.id
    let first = Message("Harbor review: 15:30, room A17.", role: .user)
    let second = Message("I’ll reserve room A17.", role: .assistant)
    let question = Message("Can you keep the room code exactly as written?", role: .user)
    let summary = "Harbor review moved to 16:00. Use room B25."
    let revised = "Harbor review moved to the north hall at 17:00."
    let code = "# Atlas 007\n\n    let hall = \"B25\"\n    print(hall)  // 50%"
    let repeated = "Room B25"
    let middle = "The schedule is ready."
    let correction = "更正，北厅。 الموعد الساعة 17:00"
    let last = "North hall, 17:00. Keep B25 free."
    let appended = "Final list saved. See you there."
    let seam = "Cafe\u{301} / B432 / صباح الخير"
    private let left = String(repeating: "场地确认后，请将入场时间和会场名称保留在同一行。\n", count: 68)
    private let right = String(repeating: "Arrivals via the north entrance only.\n", count: 63)
    var longText: String { left + seam + "\n" + right }
    var status = 200
    var fault: Fault?
    private var state = State.pair
    private var revision = UUID()
    var requests = [[String: String]]()
    var unexpected = [String]()
    var delayed: Bool { state == .busy }
    var superseded = 0
    var hold: Int?
    var held: (@MainActor () -> Void)?
    var markers: [String] { [summary, first.text, second.text, revised, question.text, middle, last, appended,
                             repeated, "opaque-fixture-error"] }

    func set(_ value: State) {
        state = value
        revision = UUID()
    }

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
        var answer = Message("16:00", role: .assistant, id: task)
        answer.turnIdentity = .init(workspaceID: cursor.workspaceID, areaID: nil, projectID: nil, chatID: chat,
            originMessageID: question.id, taskID: task, attemptID: UUID())
        room.messages = [first, second, question, answer]
        // Intentionally omit the task list. No reply selection is required.
        state.chats = [room]
        return SyncBootstrap(state: state, cursor: cursor, progress: [])
    }

    func query(_ page: Int) -> [String: String] {
        var query = ["model": binding?.uuidString ?? "none"]
        if page > 0 {
            query["page"] = String(page)
            query["revision"] = revision.uuidString
        }
        return query
    }

    private func document(_ page: Int) throws -> ChatCurrentContext {
        typealias Section = ChatCurrentContext.Section
        let pair: [Section] = [.init(role: .user, text: first.text), .init(role: .assistant, text: second.text)]
        var sections: [Section]
        let count = state == .busy ? 12 : state == .empty || state == .pair ? 1 : 3
        guard (0..<count).contains(page) else { throw ServerError.invalidResponse }
        let change = page == 1 ? fault : nil
        switch page {
        case _ where state == .busy:
            sections = [.init(role: .user, text: page == 11 ? "twelfth" : "Page \(page + 1)")]
        case 0 where state == .empty: sections = []
        case 0 where state == .pair: sections = pair
        case 0:
            sections = state == .restored ? pair : [.init(role: nil, text: state == .revised ? revised : summary)]
            sections += [
                .init(role: .user, text: question.text), .init(role: .assistant, text: code),
                .init(role: .user, text: repeated), .init(role: .assistant, text: repeated),
                .init(role: .user, text: left + "Cafe")
            ]
        case 1:
            sections = [.init(role: change == .role ? .assistant : .user,
                              text: "\u{301} / B432 / صباح الخير\n" + right, continued: true),
                        .init(role: .assistant, text: middle)]
        default:
            sections = [.init(role: .user, text: correction), .init(role: .assistant, text: last)]
            if state != .long {
                sections += [.init(role: .user, text: "Is that final?"), .init(role: .assistant, text: appended)]
            }
        }
        return .init(workspaceID: change == .workspace ? UUID() : cursor.workspaceID,
                     chatID: change == .chat ? UUID() : chat, modelID: change == .model ? UUID() : binding,
                     revision: change == .revision ? UUID() : revision, page: change == .order ? 2 : page,
                     pageCount: count, sections: sections)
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
        case "/api/v1/threads/\(chat)/current-context":
            var keys = [String: String]()
            for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
                guard keys[item.name] == nil, let value = item.value else { throw ServerError.invalidResponse }
                keys[item.name] = value
            }
            let page = keys["page"].flatMap(Int.init) ?? 0
            var checked = query(0)
            checked["page"] = "0"
            checked["revision"] = revision.uuidString
            if keys["page"] == "0", let requested = keys["revision"], requested != checked["revision"],
               keys.count == 3, keys["model"] == checked["model"] {
                requests.append(keys)
                superseded += 1
                return (409, Data())
            }
            guard keys == query(page) || keys == checked else { throw ServerError.invalidResponse }
            requests.append(keys)
            if page == 1, fault == .offline { throw URLError(.notConnectedToInternet) }
            let code = fault == .oldHost ? 404 : page == 1 && fault == .conflict ? 409 : status
            if code != 200 { return (code, Data(#"{"reason":"opaque-fixture-error"}"#.utf8)) }
            return (200, try AppJSON.encoder().encode(document(page)))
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
        if peer.delayed, url.lastPathComponent == "current-context" {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                respond()
            }
        } else if let hold = peer.hold, url.lastPathComponent == "current-context", peer.requests.last == peer.query(hold) {
            guard peer.held == nil else { throw ServerError.invalidResponse }
            peer.hold = nil
            peer.held = respond
        } else {
            respond()
        }
    }
}
#endif
