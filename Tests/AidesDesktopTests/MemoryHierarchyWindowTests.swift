#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Synchronization
import Testing
@testable import AidesDesktop

/// The window uses the normal authenticated read path. The entire ephemeral
/// session terminates here, including any unexpected request during editing.
private final class MemoryWindowTransport: URLProtocol, @unchecked Sendable {
    static let coding = Area(name: "Coding", icon: .book, sortOrder: 0)
    static let area = Area(name: "Atlas", icon: .book, sortOrder: 1)
    static let project = Project(name: "Atlas", areaID: area.id)
    static let brief = UUID(), style = UUID(), caption = UUID(), fact = UUID()
    static let pin = "src1:R1:pin:summary"
    static let withdrawn = Mutex(false)

    // Each synthetic settings window has a separate host revision.
    static let cleared = Mutex<Set<String>>([])
    private static let initialNotes: [ContextNote] = {
        var old = ContextNote(scope: .global, value: "A5")
        old.status = .candidate
        return [ContextNote(scope: .global, value: "Atlas"), old]
    }()

    private func refinementFixture(_ token: String) throws -> Data {
        if request.httpMethod == "POST" {
            let body: Data
            if let bytes = request.httpBody {
                body = bytes
            } else {
                let stream = try #require(request.httpBodyStream)
                stream.open()
                defer { stream.close() }
                var bytes = [UInt8](repeating: 0, count: 512)
                var data = Data()
                while true {
                    let count = stream.read(&bytes, maxLength: 512)
                    if count == 0 { break }
                    guard count > 0, data.count + count <= 2048 else { throw ServerError.invalidResponse }
                    data.append(contentsOf: bytes.prefix(count))
                }
                body = data
            }
            let edit = try AppJSON.decoder().decode(MemoryEdit.self, from: body)
            guard case .refinement(nil) = edit.change, edit.revision == 8,
                  Self.cleared.withLock({ $0.insert(token).inserted }) else { throw ServerError.invalidResponse }
        } else if request.httpMethod != "GET" {
            throw ServerError.invalidResponse
        }
        let cleared = Self.cleared.withLock { $0.contains(token) }
        var result = MemorySettings(revision: cleared ? 9 : 8, notes: Self.initialNotes, disabled: [])
        if !cleared { result.refinementModelID = Self.brief }
        return try AppJSON.encoder().encode(result)
    }

    private func scopeFixture(_ url: URL, zh: Bool) throws -> Data {
        let encoder = AppJSON.encoder()
        let project = ContextScope.project(Self.project.id)
        let area = ContextScope.area(Self.area.id)
        var global = ContextNote(scope: .global, topic: "Atlas", value: "A5")
        global.id = Self.fact
        global.eligible = true
        global.version = 1
        var broad = ContextNote(scope: area, type: .instruction,
                                value: zh ? "每段不超过三句话。" : "Keep paragraphs under three sentences.")
        broad.id = Self.style
        broad.version = 3
        var local = ContextNote(scope: project, type: .instruction,
                                value: zh ? "保留全部图注。" : "Keep all captions.")
        local.id = Self.caption
        local.version = 2
        let file = TurnOption(Self.brief, .reference, "Guide.pdf", "", eligible: true, version: 1, displayScope: area)
        if request.httpMethod == "GET", url.path == "/api/v1/context/memory" {
            var settings = MemorySettings(revision: 6, notes: [global, broad, local], disabled: [.global])
            settings.excluded = []
            return try encoder.encode(settings)
        }
        if request.httpMethod == "POST", url.path == "/api/v1/context/options" {
            if Self.withdrawn.withLock({ $0 }) {
                return try encoder.encode(ContextOptions(revision: 7, items: [], supportsSelectedOnly: true, supportsMessageOnly: true))
            }
            let items = [file, TurnOption(global.id, .memory, global.topic, "", eligible: true,
                                          version: global.version, displayScope: global.scope)] + [local, broad].map {
                TurnOption($0.id, .instruction, "defaults", "", eligible: false, version: $0.version, displayScope: $0.scope)
            }
            return try encoder.encode(ContextOptions(revision: 6, items: items, supportsSelectedOnly: true, supportsMessageOnly: true))
        }
        if request.httpMethod == "POST", url.path.lowercased() == "/api/v1/context/preview/\(global.id.uuidString.lowercased())/6" {
            return try encoder.encode(ContextEvidence(global.value))
        }
        if request.httpMethod == "POST", url.path.lowercased() == "/api/v1/context/preview/\(file.id.uuidString.lowercased())/6" {
            return try encoder.encode(ContextEvidence(zh ? "折页用 A5。" : "Use A5 for the leaflet."))
        }
        if request.httpMethod == "GET", url.path.hasPrefix("/api/v1/context/trace/") {
            var trace = ContextTrace()
            trace.calls = 1
            trace.sources = [
                .init(id: "R1", kind: .reference, location: .init(file.id), label: file.label),
                .init(id: "I1", kind: .instruction, location: .init(local.id, version: local.version), label: zh ? "图注" : "Captions"),
                .init(id: "I2", kind: .instruction, location: .init(broad.id, version: broad.version), label: zh ? "段落" : "Paragraphs")
            ]
            let pins = [Self.pin: "R1"]
            return try encoder.encode(ChatCitationTrace(trace: trace, anchors: pins, displayPins: pins,
                                                        displayScopes: ["I1": project, "I2": area]))
        }
        throw ServerError.invalidResponse
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        if let token = request.value(forHTTPHeaderField: "Authorization"), token.hasPrefix("Bearer scope-"),
           let url = request.url, url.host == "127.0.0.1", url.port == 53841,
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                          headerFields: [ChatPresentationProtocol.header: ChatPresentationProtocol.version]) {
            do {
                let data: Data
                if token.hasPrefix("Bearer scope-refinement-") {
                    guard url.path == "/api/v1/context/memory" else { throw ServerError.invalidResponse }
                    data = try refinementFixture(token)
                } else {
                    data = try scopeFixture(url, zh: token.hasSuffix("-zh"))
                }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                Issue.record("Unexpected operation in the read-only scope fixture")
                client?.urlProtocol(self, didFailWithError: error)
            }
            return
        }
        guard request.httpMethod == "GET", let url = request.url,
              url.path == "/api/v1/context/memory",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            Issue.record("Memory browsing and cancellation must only read the memory snapshot")
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        let zh = request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-zh"
        let notes = (1...24).map { index in
            var note = ContextNote(scope: .area(Self.coding.id),
                                   value: zh ? "第 \(index) 周的项目例会" : "Project review for week \(index)")
            note.version = 1
            return note
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(MemorySettings(revision: 1, notes: notes, disabled: []))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

@MainActor
struct MemoryHierarchyWindowTests {
    nonisolated private static var output: URL? {
        let env = ProcessInfo.processInfo.environment
        if let root = env["AIDES_MEMORY_CAPTURE"] { return URL(fileURLWithPath: root) }
        return env["AIDES_SETTINGS_EVIDENCE"].map { URL(fileURLWithPath: $0).appending(path: "memory") }
    }

    private final class HiddenPanel: NSPanel {
        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            child.alphaValue = 0
            child.ignoresMouseEvents = true
            super.addChildWindow(child, ordered: place)
        }
    }

    @Test(.enabled(if: output != nil))
    func emptyAreaDraftThenGlobalChoiceAndSearch() async throws {
        try await render(folder: #require(Self.output), context: false)
    }

    private nonisolated static var scoped: URL? {
        ProcessInfo.processInfo.environment["AIDES_CONTEXT_SCOPE_CAPTURE"].map { URL(fileURLWithPath: $0) }
    }

    @Test(.enabled(if: scoped != nil))
    func contextScopesInSettingsPickerAndReply() async throws {
        try await render(folder: #require(Self.scoped), context: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_REFINEMENT_CAPTURE"] != nil))
    func oldRefinementCanOnlyBeCleared() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_REFINEMENT_CAPTURE"])
        try await render(folder: URL(fileURLWithPath: path), context: false, refinement: true)
    }

    private func render(folder: URL, context: Bool, refinement: Bool = false) async throws {
        let quick = ProcessInfo.processInfo.environment["AIDES_CONTEXT_SCOPE_QUICK"] == "1"
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "aides.memory.tests." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: name))
        defer { preferences.removePersistentDomain(forName: name) }
        let localization = DesktopLocalization(preferences: preferences)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MemoryWindowTransport.self]
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        _ = NSApplication.shared
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        try await DesktopLocalization.$shared.withValue(localization) {
            for (index, theme) in DesktopTheme.allCases.enumerated() {
                if (context || refinement) && index > 1 { break }
                preferences.set(theme.rawValue, forKey: DesktopTheme.preferenceKey)
                for narrow in [false, true] {
                    let zh = (index == 1) != narrow
                    localization.language = zh ? .simplifiedChinese : .english
                    // SwiftUI may refresh the page outside of this task after the
                    // memory request. Keep that fallback local to this test process.
                    let defaults = UserDefaults.standard, domain = UserDefaults.argumentDomain
                    let original = defaults.volatileDomain(forName: domain)
                    var arguments = original
                    arguments["aides.language"] = localization.language.rawValue
                    defaults.setVolatileDomain(arguments, forName: domain)
                    defer { defaults.setVolatileDomain(original, forName: domain) }
                    let workspace = Workspace(preview: true)
                    try #require(workspace.isPreview)
                    let empty = Area(name: "Design", icon: .book, sortOrder: 1)
                    workspace.state = AppState()
                    workspace.state.areas = [MemoryWindowTransport.coding, empty]
                    let prefix = refinement ? "scope-refinement-\(UUID())-" : (context ? "scope-" : "fixture-")
                    let token = prefix + (zh ? "zh" : "en")
                    let peer = try ServerClient.$testSession.withValue(session) {
                        ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53841"),
                                     credential: .init(token: token, deviceID: UUID()),
                                     requests: ConnectionRequests(revoked: {}))
                    }
                    workspace.previewPeer(peer, cursor: .init(workspaceID: UUID(), generation: UUID(), position: 0))
                    try #require(workspace.deviceID != nil)
                    if refinement {
                        let key = "Bearer " + token
                        defer { _ = MemoryWindowTransport.cleared.withLock { $0.remove(key) } }
                        try await exercise(workspace, scope: .global, prefs: preferences, theme: theme,
                                           narrow: narrow, zh: zh, folder: folder, screen: "refinement")
                        #expect(MemoryWindowTransport.cleared.withLock { $0.contains(key) })
                        continue
                    }
                    if context {
                        workspace.state = CloudPreviewData.initialState()
                        let area = MemoryWindowTransport.area
                        let project = MemoryWindowTransport.project
                        workspace.state.areas = [area]
                        workspace.state.projects = [project]
                        let chat = Chat(title: zh ? "画册" : "Booklet", role: .task, projectID: project.id, areaID: area.id)
                        workspace.state.chats = [chat]
                        workspace.state.inputPolicyVersion = AppState.currentInputPolicy
                        for screen in ["project", "chat", "sources", "stale", "message", "cloud", "reply", "fact", "exchange"] {
                            if quick && screen != "cloud" && (index != 0 || !["sources", "stale", "message"].contains(screen)) { continue }
                            do {
                                try await exercise(workspace, scope: screen == "chat" ? .chat(chat.id) : .project(project.id),
                                                   prefs: preferences, theme: theme, narrow: narrow, zh: zh,
                                                   folder: folder, screen: screen)
                            } catch {
                                Issue.record("Scope capture failed for \(screen), narrow=\(narrow), zh=\(zh) (\(type(of: error)))")
                            }
                        }
                        continue
                    }
                    for scope in [ContextScope.area(empty.id), .global] {
                        try await exercise(workspace, scope: scope, prefs: preferences, theme: theme,
                                           narrow: narrow, zh: zh, folder: folder)
                    }
                }
            }
        }
    }

    private func exercise(_ workspace: Workspace, scope: ContextScope, prefs: UserDefaults,
                          theme: DesktopTheme, narrow: Bool, zh: Bool, folder: URL, screen: String = "") async throws {
        let size = CGSize(width: narrow ? 336 : 796, height: screen.isEmpty ? 548 : 750)
        let type = DesktopTypography(ui: narrow ? 20 : 13)
        let content: AnyView
        switch screen {
        case "sources", "cloud", "stale", "message", "fact":
            let model = try #require(workspace.state.chatModels.first {
                ["cloud", "fact"].contains(screen) ? $0.kind == (narrow ? .qwen : .openAI) : $0.kind.isLocal
            })
            var chat = try #require(workspace.state.chats.first)
            chat.modelID = model.id
            workspace.state.chats = [chat]
            workspace.turnSelections[chat.id] = nil
            let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
            content = AnyView(ChatContextPicker(workspace: workspace, chat: chat, model: model, target: target, consume: { _ in }))
        case "exchange":
            let message = Message("Atlas", role: .user)
            workspace.state.chats[0].messages = [message]
            content = AnyView(MemorySettingsView(workspace: workspace, initial: .chat(workspace.state.chats[0].id),
                                                 message: message))
        case "reply":
            let message = Message("A5", role: .assistant, presentation: .init(blocks: [
                .init(id: MemoryWindowTransport.pin, kind: "markdown", fallback: "A5", text: "A5")
            ]))
            let sources = ChatSources()
            content = AnyView(UsedContext(workspace: workspace, message: message, sources: sources)
                .environment(\.chatSources, sources).padding(18))
        case "chat":
            let owner = MemoryOwner(id: scope, session: try #require(ChatSession(workspace)), origin: scope)
            content = AnyView(MemoryOriginSheet(workspace: workspace, owner: owner))
        default:
            content = AnyView(MemorySettingsView(workspace: workspace, initial: scope))
        }
        let page = content
            .frame(width: size.width, height: size.height)
            .background(theme.palette(dark: narrow).surface.color)
            .desktopColors()
            .defaultAppStorage(prefs)
            .environment(\.desktopTypography, type)
            .environment(\.colorScheme, narrow ? .dark : .light)
            .environment(\.locale, L10n.locale)
            .font(type.uiFont(.body))
        let host = NSHostingView(rootView: page)
        let panel = HiddenPanel(contentRect: .init(origin: .zero, size: size),
                                styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.appearance = NSAppearance(named: narrow ? .darkAqua : .aqua)
        panel.contentView = host
        panel.orderBack(nil)

        func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
            if let child = view as? T { return [child] }
            return view.subviews.flatMap { views(type, in: $0) }
        }
        func elements() -> [AnyObject] {
            var windows: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 22, y: 22)))
            var nodes: [AnyObject] = [], pending: [AnyObject] = [host]
            var seen = Set<ObjectIdentifier>()
            while let node = pending.popLast(), nodes.count < 1000 {
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                nodes.append(node)
                pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return nodes
        }
        func control(_ id: String) -> AnyObject? {
            elements().first { $0.accessibilityIdentifier?() == id }
        }
        func named(_ title: String) -> AnyObject? {
            elements().first { $0.accessibilityLabel?() == title || $0.accessibilityTitle?() == title ||
                ($0.accessibilityRole?() == .staticText && ($0.accessibilityValue?() as String?) == title) }
        }
        func settle(_ ready: () -> Bool, sourceLocation: Testing.SourceLocation = #_sourceLocation) async throws {
            let end = ContinuousClock.now + .seconds(3)
            repeat {
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
                if ready() { return }
            } while ContinuousClock.now < end
            if !screen.isEmpty { try capture(screen + "-missing") }
            try #require(ready(), sourceLocation: sourceLocation)
        }
        func capture(_ stage: String) throws {
            #expect(host.bounds.size == size)
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let data = try #require(image.representation(using: .png, properties: [:]))
            let stem = theme.rawValue + (zh ? "-zh" : "-en") + (narrow ? "-narrow-" : "-wide-")
            try data.write(to: folder.appending(path: stem + stage + ".png"))
        }

        func press(_ id: String, location: Testing.SourceLocation = #_sourceLocation) async throws {
            try await settle({ control(id) != nil }, sourceLocation: location)
            let pressed = elements().contains { node in
                guard node.accessibilityIdentifier?() == id else { return false }
                if let toggle = node as? NSSwitch {
                    // AppKit can report false after delivering a switch action.
                    // Press once and verify the resulting view and selection.
                    guard toggle.isEnabled, toggle.state == .off else { return false }
                    _ = toggle.accessibilityPerformPress()
                    return true
                }
                return node.accessibilityPerformPress?() == true
            }
            if !pressed { try capture(screen + "-unpressed") }
            try #require(pressed, sourceLocation: location)
        }
        func reveal(_ id: String) async throws {
            try await Task.sleep(for: .milliseconds(220))
            host.layoutSubtreeIfNeeded()
            let rect = try #require(control(id)?.accessibilityFrame?())
            let scroll = try #require(views(NSScrollView.self, in: host).max {
                ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0)
            })
            let document = try #require(scroll.documentView)
            let controlRect = document.convert(panel.convertFromScreen(rect), from: nil)
            let clip = scroll.contentView
            var viewport = clip.bounds
            viewport.origin.y = controlRect.midY - viewport.height * 0.32
            clip.scroll(to: clip.constrainBoundsRect(viewport).origin)
            scroll.reflectScrolledClipView(clip)
            try await Task.sleep(for: .milliseconds(180))
            host.layoutSubtreeIfNeeded()
            #expect(clip.bounds.intersects(controlRect))
        }
        let factID = MemoryWindowTransport.fact.uuidString
        if screen == "fact" {
            try await settle { named(ReplyMemoryNotice.cloud) != nil }
            #expect(named(ReplyMemoryNotice.local) == nil)
            #expect(named(zh ? "工作区记忆（第 1 版）" : "Workspace memory (version 1)") != nil)
            try await press("preview-" + factID)
            try await settle { named("A5") != nil }
            try await press("select-" + factID)
            try await reveal("chat-saved-memory-scope")
            try capture(screen)
            if narrow {
                try await reveal("select-" + factID)
                try capture("fact-row")
            }
            try await press("chat-context-use-once")
            let selection = try #require(workspace.turnSelections[workspace.state.chats[0].id])
            #expect(selection.approved == [MemoryWindowTransport.fact])
            #expect(!selection.lookup && selection.subagents != true)
            return
        }
        if ["cloud", "sources", "stale", "message"].contains(screen) {
            func hasScopeHint(enabled: Bool) -> Bool {
                // SwiftUI's static text can expose AXValue without casting to
                // NSAccessibilityProtocol. Use the same full lookup as the cloud warning.
                let hint = switch (screen == "message", enabled) {
                case (true, false):
                    L10n.text("When enabled, only your message text is used. This clears other source choices for this turn and skips chat history, memory, preferences, skills and lookups.")
                case (true, true):
                    L10n.text("This reply uses only your message text. It skips chat history, memory, preferences, skills and lookups.")
                case (false, false):
                    L10n.text("When enabled, this reply uses only attachments and selected documents. It skips history, saved preferences and additional lookups. A selected skill may guide formatting.")
                case (false, true):
                    L10n.text("This reply uses only attachments and selected documents. It skips history, saved preferences and additional lookups. A selected skill may guide formatting.")
                }
                let prefix = enabled ? (zh ? "本轮只使用" : "This reply uses only") : (zh ? "开启后，" : "When enabled,")
                return hint.hasPrefix(prefix) && named(hint) != nil
            }
            let file = MemoryWindowTransport.brief.uuidString
            if screen == "message" {
                try await settle { hasScopeHint(enabled: false) }
                try await press("chat-message-only")
                try await settle { control("preview-" + file) == nil && hasScopeHint(enabled: true) }
                try await reveal("chat-message-only")
                try capture(screen)
                return
            }
            if screen == "cloud" {
                try await press("chat-context-lookup")
                try await settle { named(L10n.text("Lookups may send this cloud model permitted results beyond your selection, including other areas and projects. Local-only content is excluded.")) != nil }
                try await reveal("chat-context-lookup")
                let model = try #require(workspace.state.chatModels.first { $0.id == workspace.state.chats.first?.modelID })
                let recipient = (zh ? "接收方 " : "Recipient ") + workspace.state.billingLabel(for: model)
                let frame = try #require(named(recipient)?.accessibilityFrame?())
                #expect(host.bounds.contains(host.convert(panel.convertFromScreen(frame), from: nil)))
                try capture(screen)
                let original = workspace.state
                defer { workspace.state = original }
                if narrow {
                    let index = try #require(original.cloudConnections?.firstIndex { $0.id == model.connectionID })
                    workspace.state.cloudConnections?[index].isEnabled = false
                } else {
                    let alternate = try #require(original.cloudConnections?.first { $0.method == .chatGPTSubscription })
                    let changed = workspace.state.enableCloudConnection(alternate.id)
                    try #require(changed)
                }
                workspace.state.revision += 1
                try await settle { named(L10n.text("Review sources after a model or permission change.")) != nil }
                #expect(named(recipient) == nil && control("chat-context-lookup") == nil)
                #expect(workspace.turnSelections.isEmpty)
                return
            }
            let excerpt = zh ? "折页用 A5。" : "Use A5 for the leaflet."
            try await press("preview-" + file)
            try await settle { named(excerpt) != nil }
            try await press("select-" + file)
            try await settle { control("chat-selected-only") != nil }
            if screen == "stale" {
                MemoryWindowTransport.withdrawn.withLock { $0 = true }
                defer { MemoryWindowTransport.withdrawn.withLock { $0 = false } }
                workspace.state.revision += 1
                try await settle { control("chat-sources-reselect") != nil }
                #expect(named(excerpt) == nil && control("select-" + file) == nil)
                try capture(screen)
                try await press("chat-sources-reselect")
                try await settle { control("chat-message-only") != nil }
                #expect(named(excerpt) == nil && control("select-" + file) == nil)
                #expect(workspace.turnSelections.isEmpty)
                return
            }
            workspace.state.revision += 1
            try await Task.sleep(for: .milliseconds(150))
            try await settle { named(excerpt) != nil && control("chat-selected-only") != nil }
            #expect(named(ReplyMemoryNotice.local) != nil && named(ReplyMemoryNotice.cloud) == nil)
            #expect(control("select-" + factID) == nil)
            try await reveal("chat-saved-memory-scope")
            try capture(screen)
            try await reveal("chat-selected-only")
            try await settle { hasScopeHint(enabled: false) }
            if ProcessInfo.processInfo.environment["AIDES_CONTEXT_SCOPE_QUICK"] == "1" { try capture("limited-off") }
            try await press("chat-selected-only")
            try await settle { control("preview-" + MemoryWindowTransport.style.uuidString) == nil && hasScopeHint(enabled: true) }
            #expect(control("chat-saved-memory-scope") == nil)
            try await reveal("chat-selected-only")
            try capture("limited")
            try await press("chat-context-use-once")
            let chat = try #require(workspace.state.chats.first)
            #expect(workspace.turnSelections[chat.id]?.documents == [MemoryWindowTransport.brief])
            #expect(workspace.turnSelections[chat.id]?.selectedOnly == true)
            return
        }
        // SwiftUI propagates DisclosureGroup's identifier to its children on
        // macOS. Check the actual visible fields, not a child identifier.
        func containsText(_ text: String) -> Bool {
            elements().contains { node in
                let label = node.accessibilityLabel?() ?? ""
                let title = node.accessibilityTitle?() ?? ""
                let value = node.accessibilityRole?() == .staticText
                    ? (node.accessibilityValue?() as String?) ?? ""
                    : ((node as? NSAccessibilityProtocol)?.accessibilityValue() as? String) ?? ""
                return [label, title, value].contains { $0.contains(text) }
            }
        }
        if screen == "exchange" {
            try await settle { control("memory-exchange-automatic") != nil }
            #expect(containsText(zh ? "主页历史记录将永久删除" : "permanently deletes Home history"))
            try capture(screen)
            return
        }
        if screen == "reply" {
            try await press("chat-source-list")
            try await settle {
                containsText(zh ? "3 个来源" : "3 sources") &&
                    containsText(zh ? "第 2 版" : "Version 2") && containsText(zh ? "第 3 版" : "Version 3")
            }
            // AX exposes labels before the visual disclosure has finished.
            try await Task.sleep(for: .milliseconds(450))
            host.layoutSubtreeIfNeeded()
            try capture(screen)
            return
        }
        try await settle { control("memory-add") != nil }
        if screen == "refinement" {
            let clear = "memory-clear-refinement"
            try await settle { control(clear) != nil }
            #expect(views(DesktopPickerTrigger.self, in: host).allSatisfy { $0.accessibilityIdentifier() == "memory-scope" })
            try capture(screen)
            try await press(clear)
            try await settle { control(clear) == nil && control("memory-add")?.isAccessibilityEnabled?() == true }
            #expect(control("memory-automatic") != nil)
            #expect(named("Atlas") != nil && named("A5") != nil)
            #expect(named(L10n.text("Accept")) != nil)
            try capture("cleared")
            return
        }
        if !screen.isEmpty {
            try await settle { control("memory-paused-parent") != nil }
            try await press("memory-inherited")
            try await settle { named(zh ? "每段不超过三句话。" : "Keep paragraphs under three sentences.") != nil }
            #expect(named(ReplyMemoryNotice.local) != nil && named(ReplyMemoryNotice.cloud) != nil)
            #expect(named(zh ? "保留全部图注。" : "Keep all captions.") != nil)
            try await Task.sleep(for: .milliseconds(450))
            host.layoutSubtreeIfNeeded()
            try capture(screen)
            if narrow {
                try #require(panel.makeFirstResponder(nil))
                panel.recalculateKeyViewLoop()
                var reached = false
                for _ in 0..<16 {
                    panel.selectNextKeyView(nil)
                    try await Task.sleep(for: .milliseconds(120))
                    guard let button = control("memory-add"), let frame = button.accessibilityFrame?() else { continue }
                    if button.isAccessibilityFocused?() == true {
                        reached = true
                        break
                    }
                    guard let view = panel.firstResponder as? NSView else { continue }
                    let focused = view.convert(view.bounds, to: nil)
                    if panel.convertFromScreen(frame).contains(CGPoint(x: focused.midX, y: focused.midY)) {
                        reached = true
                        break
                    }
                }
                try await Task.sleep(for: .milliseconds(350))
                try capture(screen + "-tab")
                #expect(reached)
                let frame = try #require(control("memory-add")?.accessibilityFrame?())
                #expect(host.bounds.contains(host.convert(panel.convertFromScreen(frame), from: nil)))
                if reached {
                    let space = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                        context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
                    panel.sendEvent(space)
                    try await settle { control("memory-save") != nil }
                    let cancel = try #require(named(L10n.text("Cancel")))
                    try #require(cancel.accessibilityPerformPress?() == true)
                    try await settle { control("memory-add") != nil && control("memory-save") == nil }
                }
            }
            return
        }
        try #require(named(zh ? "添加记忆" : "Add memory") != nil)
        #expect(control("memory-search") == nil)
        if scope != .global {
            #expect(control("memory-scope") == nil)
            #expect(named(L10n.text("Scope")) == nil)
            #expect(views(DesktopPickerTrigger.self, in: host).isEmpty)
            #expect(control("memory-add-instructions") != nil)
            try capture("empty")
            let start = try #require(control("memory-add"))
            try #require(start.accessibilityPerformPress?() == true)
            try await settle { control("memory-save") != nil }
            // An unspecified proposal in the shared settings row can otherwise
            // collapse the editor to the width of the placeholder.
            let topic = try #require(views(NSTextField.self, in: host).first { $0.isEditable })
            #expect(topic.bounds.width >= 220)
            #expect(host.bounds.contains(host.convert(topic.bounds, from: topic)))
            let content = try #require(views(NSTextView.self, in: host).first { $0.isEditable && !$0.isFieldEditor })
            let draft = zh ? "只保留在草稿中" : "Draft only"
            content.insertText(draft, replacementRange: content.selectedRange())
            try await settle { control("memory-save")?.isAccessibilityEnabled?() == true }
            #expect(content.string == draft)
            try capture("draft")
            content.insertText("", replacementRange: NSRange(location: 0, length: draft.utf16.count))
            try await settle { control("memory-save")?.isAccessibilityEnabled?() == false }
            let cancel = try #require(named(L10n.text("Cancel")))
            try #require(cancel.accessibilityPerformPress?() == true)
            try await settle { control("memory-add") != nil && control("memory-save") == nil }
            #expect(control("memory-search") == nil)
            return
        }

        let picker = try #require(views(DesktopPickerTrigger.self, in: host).first {
            $0.accessibilityIdentifier() == "memory-scope"
        })
        #expect(picker.accessibilityLabel() == L10n.text("Scope"))
        try capture("global")
        try #require(picker.accessibilityPerformPress())
        let popup = try #require(panel.childWindows?.first as? DesktopPickerPanel)
        let rows = try #require(popup.contentView?.accessibilityChildren() as? [DesktopPickerButton])
        let coding = try #require(rows.first { $0.accessibilityLabel()?.contains("Coding") == true })
        try #require(coding.accessibilityPerformPress())
        try await settle { control("memory-search") != nil }
        #expect(picker.accessibilityValue() as? String == coding.accessibilityLabel())
        #expect(control("memory-add-instructions") != nil)
        try capture("area-list")
        let search = try #require(views(NSTextField.self, in: host).first { $0.isEditable })
        try #require(panel.makeFirstResponder(search))
        let editor = try #require(search.currentEditor() as? NSTextView)
        let oldNote = zh ? "第 24 周的项目例会" : "Project review for week 24"
        let firstNote = zh ? "第 1 周的项目例会" : "Project review for week 1"
        editor.insertText("24", replacementRange: editor.selectedRange())
        try await settle { named(oldNote) != nil && named(firstNote) == nil }
        try capture("found")
        editor.insertText("no-such-memory", replacementRange: NSRange(location: 0, length: 2))
        let noResults = L10n.text("No matching memories.")
        try await settle { named(noResults) != nil }
        #expect(control("memory-add-instructions") != nil)
        try capture("no-matches")
        let clear = try #require(named(L10n.text("Clear search")))
        try #require(clear.accessibilityPerformPress?() == true)
        try await settle { search.stringValue.isEmpty && named(noResults) == nil && named(firstNote) != nil }
        #expect(control("memory-search") != nil)
        #expect(panel.firstResponder === search.currentEditor())
        try capture("cleared")
    }
}
#endif
