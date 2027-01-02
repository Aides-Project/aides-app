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
        if request.httpMethod == "GET", url.path == "/api/v1/context/memory" {
            return try encoder.encode(MemorySettings(revision: 6, notes: [global, broad, local], disabled: [.global]))
        }
        if request.httpMethod == "GET", url.path.hasPrefix("/api/v1/context/trace/") {
            var trace = ContextTrace()
            trace.calls = 1
            trace.sources = [
                .init(id: "R1", kind: .reference, location: .init(Self.brief), label: "Guide.pdf"),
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
            if index == 24 { note.source = Self.fact }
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
    func contextScopesInSettingsAndReply() async throws {
        try await render(folder: #require(Self.scoped), context: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_REFINEMENT_CAPTURE"] != nil))
    func oldRefinementCanOnlyBeCleared() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_REFINEMENT_CAPTURE"])
        try await render(folder: URL(fileURLWithPath: path), context: false, refinement: true)
    }

    private func render(folder: URL, context: Bool, refinement: Bool = false) async throws {
        let quick = context && ProcessInfo.processInfo.environment["AIDES_CONTEXT_SCOPE_QUICK"] == "1"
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
                if (context || refinement) && index > (quick ? 0 : 1) { break }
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
                        for screen in ["project", "chat", "reply"] {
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
            #expect(containsText(zh ? "管理对应范围" : "manage saved memories"))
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
        #expect(named(L10n.text("From a chat · Local only")) != nil)
        #expect(named(L10n.text("Forget")) != nil)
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

        // A memory retained from a previous version is still editable in
        // its original scope. Opening and cancelling must not upgrade it.
        let active = try #require(search.currentEditor() as? NSTextView)
        active.insertText("24", replacementRange: active.selectedRange())
        try await settle { named(oldNote) != nil && named(firstNote) == nil }
        let edit = try #require(named(L10n.text("Edit")))
        try #require(edit.accessibilityPerformPress?() == true)
        try await settle { control("memory-save")?.isAccessibilityEnabled?() == true }
        #expect(named(L10n.text("Edit memory")) != nil)
        #expect(named(L10n.text("Eligible for cloud approval")) == nil)
        #expect(control("memory-expiry-toggle") != nil)
        #expect(picker.accessibilityValue() as? String == coding.accessibilityLabel())
        try capture("legacy-edit")
        let cancel = try #require(named(L10n.text("Cancel")))
        try #require(cancel.accessibilityPerformPress?() == true)
        try await settle { control("memory-save") == nil && named(oldNote) != nil }
        #expect(named(L10n.text("Forget")) != nil)
        #expect(search.stringValue == "24")
    }
}
#endif
