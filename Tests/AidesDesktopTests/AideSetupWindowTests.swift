#if DEBUG
import AidesCore
import AppKit
import Darwin
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run alone with a fresh temporary home. Only these transparent panels receive
/// key events. The actual setup client has a private, in-memory URLProtocol.
@MainActor
struct AideSetupWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AIDE_WINDOWS"] != nil))
    func embeddedPickerAndNameThroughCreation() async throws {
        let env = ProcessInfo.processInfo.environment
        let path = try #require(env["AIDES_AIDE_WINDOWS"])
        let home = try #require(env["HOME"])
        try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: path))
        try #require(home.hasPrefix("/private/tmp/aides-language-windows-home."))
        try #require(!CloudPreviewData.isPreview && home == env["CFFIXED_USER_HOME"])
        try #require((home as NSString).deletingLastPathComponent == "/private/tmp")
        let actual = try #require(realpath(NSHomeDirectory(), nil))
        defer { free(actual) }
        try #require(String(cString: actual) == home)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Native editing and deferred SwiftUI updates must see the same live
        // localization as the button handler, including on the final click.
        let domain = try #require(DesktopLocalization.isolatedWindowDomain)
        let isolated = try #require(DesktopLocalization.isolatedWindowPreferences)
        try #require(isolated.object(forKey: "aides.language") == nil)
        defer { isolated.removePersistentDomain(forName: domain) }
        let languages = AppLanguage.allCases
        let required: Set<String> = ["en", "zh-Hans", "zh-Hant", "fr", "es", "ja", "ar"]
        try #require(required.isSubset(of: Set(languages.map(\.rawValue))))
        _ = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        for repeated in [false, true] {
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 1, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: repeated, keyCode: 36))
            let click = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [],
                timestamp: 2, windowNumber: 0, context: nil, eventNumber: 1, clickCount: repeated ? 2 : 1, pressure: 1))
            #expect(AideSetupPage.acceptsConfirmation(key) == !repeated)
            #expect(AideSetupPage.acceptsConfirmation(click) == !repeated)
        }
        for (index, language) in languages.enumerated() {
            for narrow in [true, false] {
                let finish = narrow ? languages[(index + 1) % languages.count] : language
                DesktopLocalization.shared.language = language
                let folder = directory.appending(path: language.rawValue + (narrow ? "-390" : "-820"))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                let screen = try SetupScreen(narrow: narrow, folder: folder)
                defer { screen.close() }
                try await screen.exercise(language: language, finish: finish)
            }
        }
    }
}

/// Match the key-window environment of the sidebar fixture without activating
/// the app, ordering a window front or assigning the naming field any focus.
@MainActor
final class AideWindowPanel: NSPanel {
    override var isKeyWindow: Bool { true }

    func diagnose(_ location: Testing.SourceLocation, present: (String) -> Bool) {
        let ids = ["chat-model-picker", "chat-model-search", "aide-setup-name", "aide-setup-back", "aide-setup-next"]
        let editor = firstResponder as? NSTextView
        let responder = firstResponder.map { String(describing: type(of: $0)) } ?? "none"
        let range = editor.map { NSStringFromRange($0.selectedRange()) } ?? "none"
        print("Aide timeout \(location.line) key=\(isKeyWindow) appKey=\(NSApp.keyWindow === self) AX=\(ids.filter(present))")
        print("Responder=\(responder) length=\(editor?.string.utf16.count ?? -1) range=\(range) marked=\(editor?.hasMarkedText() == true)")
        func inspect(_ view: NSView) {
            if let input = view as? NSTextField, input.isEditable {
                print("Input AX \(input.isAccessibilityElement()) id=\(input.accessibilityIdentifier()) label=\(input.accessibilityLabel() ?? "-") role=\(String(describing: input.accessibilityRole()))")
                print("Input \(type(of: input)) enabled=\(input.isEnabled) frame=\(input.visibleRect) length=\(input.stringValue.utf16.count) editing=\(input.currentEditor() != nil)")
            }
            for child in view.subviews { inspect(child) }
        }
        if let contentView { inspect(contentView) }
    }
}

@MainActor
private final class SetupScreen: AideWindowReceiving {
    private let panel: AideWindowPanel
    private let folder: URL
    private let narrow: Bool
    private let suite: String
    private let preferences: UserDefaults
    private let session: URLSession
    private let next = "aide-setup-next"
    private let back = "aide-setup-back"
    private let name = "aide-setup-name"
    private let picker = "chat-model-picker"

    @MainActor @Observable fileprivate final class Page {
        var workspace: Workspace
        var managed = [ChatModelSetup]()
        var created = [Chat]()
        init(_ workspace: Workspace) { self.workspace = workspace }
    }

    private struct Root: View {
        let page: Page
        var body: some View {
            AideSetupPage(workspace: page.workspace, manageModels: { page.managed.append($0) },
                          created: { page.created.append($0) })
        }
    }

    private let page: Page
    private var workspace: Workspace { page.workspace }
    private var requests = [AideSetup]()

    init(narrow: Bool, folder: URL) throws {
        self.folder = folder
        self.narrow = narrow
        let suite = "Aides.Setup." + UUID().uuidString
        self.suite = suite
        let preferences = try #require(UserDefaults(suiteName: suite))
        self.preferences = preferences
        preferences.set(narrow ? "dark" : "light", forKey: "aides.appearance")
        preferences.set(narrow ? 20 : 13, forKey: DesktopTypography.uiKey)
        let session = AideWindowTransport.session()
        self.session = session
        let workspace = try AideWindowTransport.peer(session)
        if narrow {
            let connection = CloudPreviewData.save(.openAIKey, to: &workspace.state)
            let enabled = workspace.state.enableCloudConnection(connection)
            try #require(enabled && workspace.state.chatModels.allSatisfy { !$0.kind.isLocal })
        } else {
            workspace.state.models = [ModelProfile(name: "Atlas", kind: .mlx, endpoint: "", model: "atlas",
                                                   downloadAvailable: true, contextLength: 32_768)]
        }
        workspace.state.settings.defaultModelID = workspace.state.chatModels.first?.id
        page = Page(workspace)
        let size = CGSize(width: narrow ? 390 : 820, height: narrow ? 522 : 650)
        panel = AideWindowPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        AideWindowTransport.screen = self
        panel.contentView = NSHostingView(rootView: Root(page: page).frame(width: size.width, height: size.height)
            .environment(\.appearsActive, true).desktopWindowStyle().defaultAppStorage(preferences))
        panel.orderBack(nil)
    }

    func close() {
        panel.makeFirstResponder(nil)
        panel.close()
        AideWindowTransport.screen = nil
        session.invalidateAndCancel()
        preferences.removePersistentDomain(forName: suite)
    }

    func receive(_ setup: AideSetup) throws -> Data {
        requests.append(setup)
        guard setup.workspaceID == workspace.currentWorkspaceID, setup.expectedRoute.available(in: workspace.state),
              workspace.state.aideChat == nil else { throw ServerError.invalidResponse }
        // Return an opaque fixture greeting. Its localization is the host's
        // responsibility. Here we verify the exact request and response ID.
        var reply = workspace.state
        reply.revision += 1
        reply.chats.append(.aide(name: setup.name, modelID: setup.expectedRoute.modelID, greeting: "Fixture"))
        return try AppJSON.encoder().encode(reply)
    }

    func exercise(language: AppLanguage, finish: AppLanguage) async throws {
        let boundaries = language == .english && narrow
        if boundaries {
            let ready = workspace
            page.workspace = try AideWindowTransport.peer(session)
            try await checkEmptyAndUnavailable()
            page.workspace = ready
        }
        let rows = ChatModelCatalog(workspace.state).rows
        let choice = try #require(rows.last)
        let defaultID = try #require(workspace.state.settings.defaultModelID)
        let model = "chat-model-" + choice.id.uuidString
        try await wait { self.node(model) != nil && self.node("chat-model-search") != nil }
        try checkPage(naming: false, enabled: false)
        #expect(node(model)?.isAccessibilitySelected?() != true)
        try capture("models")
        if narrow {
            // Filter down to the non-default model. Highlighting a matching
            // result cannot authorize it. Return selects without advancing.
            let other = "chat-model-" + defaultID.uuidString
            try #require(choice.id != defaultID && node(other) != nil)
            let search = try #require(field(in: panel.contentView))
            try #require(panel.makeFirstResponder(search))
            let text = try #require(search.currentEditor() as? NSTextView)
            replace(text, with: choice.route.model)
            try await wait { self.node(other) == nil && self.node(model) != nil }
            try checkPage(naming: false, enabled: false)
            #expect(node(model)?.isAccessibilitySelected?() != true)
            try capture("highlighted")
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            text.keyDown(with: event)
        } else {
            try press(model)
        }
        try await wait { self.node(model)?.isAccessibilitySelected?() == true }
        try checkPage(naming: false, enabled: true)
        #expect(workspace.state.settings.defaultModelID == defaultID)
        try capture("selected")
        try press(next)
        let first = try await namingField(expected: "Aide")
        try checkPage(naming: true, enabled: true)
        try #require(first.selectedRange() == NSRange(location: 4, length: 0), "Insertion point must follow e")
        try capture("name")
        let draft = narrow ? "小安 [Aide]* ليلى" : "Aide"
        if narrow {
            replace(first, with: "   ")
            try await wait { self.node(self.next)?.isAccessibilityEnabled?() == false }
            try capture("blank")
            replace(first, with: String(repeating: "x", count: AideSetup.maximumNameLength + 1))
            try await wait { self.node(self.next)?.isAccessibilityEnabled?() == false }
            replace(first, with: draft)
            try await wait { self.node(self.next)?.isAccessibilityEnabled?() == true }
        }
        try press(back)
        try await wait(transition: true) { self.node(model)?.isAccessibilitySelected?() == true && self.node(self.name) == nil }
        try checkPage(naming: false, enabled: true)
        try press(next)
        _ = try await namingField(expected: draft)
        try capture("returned")

        var expected = choice.route
        if boundaries {
            // A credential change on the same profile invalidates selection.
            // Re-select explicitly, then switch workspace in the same view.
            let connection = CloudPreviewData.save(.openAIKey, to: &workspace.state)
            let enabled = workspace.state.enableCloudConnection(connection)
            try #require(enabled)
            try #require(!expected.available(in: workspace.state))
            try await wait { self.node(self.next)?.isAccessibilityEnabled?() == false }
            try capture("changed")
            try press(back)
            try await wait(transition: true) { self.node(model) != nil }
            try checkPage(naming: false, enabled: false)
            try press(model)
            try await wait { self.node(self.next)?.isAccessibilityEnabled?() == true }
            try press(next)
            _ = try await namingField(expected: draft)
            // Lose the stream without changing leases. Do not keep an
            // actionable route, but retain the typed name on this device.
            let prior = try #require(ChatSession(workspace))
            workspace.connectionError = "Interrupted"
            try await wait { self.node(self.next) == nil && self.node(self.name) == nil }
            try #require(self.requests.isEmpty && self.field(in: self.panel.contentView) == nil)
            workspace.connectionError = nil
            try #require(ChatSession(workspace) == prior)
            try await wait { self.node(model) != nil }
            try checkPage(naming: false, enabled: false)
            try press(model)
            try await wait { self.node(self.next)?.isAccessibilityEnabled?() == true }
            try press(next)
            _ = try await namingField(expected: draft)
            let other = try AideWindowTransport.peer(session)
            other.state = workspace.state
            page.workspace = other
            try await wait { self.node(model) != nil && self.node(self.name) == nil }
            try checkPage(naming: false, enabled: false)
            try press(model)
            try await wait { self.node(self.next)?.isAccessibilityEnabled?() == true }
            try press(next)
            let reset = try await namingField(expected: "Aide")
            replace(reset, with: draft)
            expected = try #require(ChatModelCatalog(other.state).rows.first { $0.id == choice.id }?.route)
        }
        try #require(requests.isEmpty && page.created.isEmpty && workspace.state.chats.isEmpty)
        DesktopLocalization.shared.language = finish
        try await wait { self.hasTitle(self.next, L10n.lookup("aide.next")) }
        try checkPage(naming: true, enabled: true)
        if narrow { try capture("switched") }
        let submitted = AideSetup(workspaceID: try #require(workspace.currentWorkspaceID), expectedRoute: expected,
                                  name: draft, language: finish.rawValue)
        try press(next)
        try await wait { !self.page.created.isEmpty }
        try #require(requests == [submitted])
        let aide = try #require(workspace.state.aideChat)
        #expect(page.created.map(\.id) == [aide.id] && aide.title == draft && aide.modelID == choice.id)
        #expect(aide.messages.map(\.text) == ["Fixture"] && workspace.state.tasks.isEmpty)
        print("Aide setup \(folder.lastPathComponent): caret=4, finish=\(finish.rawValue), POST /aide x1")
    }

    private func checkEmptyAndUnavailable() async throws {
        workspace.state.supportsAide = false
        try await wait { self.node("aide-setup-header") != nil && self.node(self.picker) == nil }
        #expect(node(next) == nil)
        try capture("older-host")
        workspace.state.supportsAide = true
        workspace.state.models = [ModelProfile(name: "Missing", kind: .mlx, endpoint: "", model: "missing",
                                               downloadAvailable: false)]
        try await wait { self.node("chat-model-connect") != nil }
        try checkPage(naming: false, enabled: false)
        try capture("empty")
        try press("chat-model-connect")
        try press("chat-model-download")
        try press("chat-model-series")
        try await wait { self.node("chat-model-manage") != nil }
        try capture("series")
        try press("chat-model-manage")
        #expect(page.managed == [.cloud, .local, .manage])
        try press("chat-model-series")
        try await wait { self.node("chat-model-connect") != nil }
        // A newly connected provider must become visible in the already open
        // picker. Neither default nor keyboard highlight selects the route.
        let connection = CloudPreviewData.save(.openAIKey, to: &workspace.state)
        let enabled = workspace.state.enableCloudConnection(connection)
        try #require(enabled)
        let first = try #require(ChatModelCatalog(workspace.state).rows.first)
        workspace.state.settings.defaultModelID = first.id
        let row = "chat-model-" + first.id.uuidString
        try await wait { self.node(row) != nil }
        try checkPage(naming: false, enabled: false)
        #expect(node(row)?.isAccessibilitySelected?() != true)
        try capture("first-cloud")
    }

    private func namingField(expected: String) async throws -> NSTextView {
        try await wait(transition: true) {
            guard let field = self.field(in: self.panel.contentView),
                  let current = field.currentEditor() as? NSTextView else { return false }
            return self.node(self.name) != nil && self.node(self.picker) == nil &&
                self.panel.firstResponder === current &&
                current.string == expected && field.isAccessibilityElement() &&
                field.accessibilityRole() == .textField && field.accessibilityIdentifier() == self.name &&
                field.accessibilityLabel() == L10n.text("Name")
        }
        let editor = try #require(panel.firstResponder as? NSTextView)
        try #require(editor.window === panel && editor.string == expected)
        return editor
    }

    private func replace(_ editor: NSTextView, with string: String) {
        editor.insertText(string, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    }

    private func field(in view: NSView?) -> NSTextField? {
        if let input = view as? NSTextField, input.isEditable { return input }
        for child in view?.subviews ?? [] {
            if let hit = field(in: child) { return hit }
        }
        return nil
    }

    private func checkPage(naming: Bool, enabled: Bool) throws {
        let content = try #require(panel.contentView)
        let bounds = panel.convertToScreen(content.convert(content.bounds, to: nil))
        let rtl = DesktopLocalization.shared.language.layoutDirection == .rightToLeft
        try #require(panel.attachedSheet == nil && node("chat-model-cancel") == nil)
        try #require(node("aide-setup-header") != nil && (node(picker) == nil) == naming)
        let title = try #require(node("workspace-page-title")?.accessibilityFrame?())
        #expect(abs(bounds.maxY - title.midY - 25) < 3)
        #expect(abs((rtl ? bounds.maxX - title.maxX : title.minX - bounds.minX) - 20) < 3)
        try #require(node(next)?.isAccessibilityEnabled?() == enabled && hasTitle(next, L10n.lookup("aide.next")))
        let front = try #require(node(next)?.accessibilityFrame?())
        #expect(bounds.contains(front) && front.midY < bounds.minY + 55)
        #expect(rtl ? front.midX < bounds.midX : front.midX > bounds.midX)
        if naming {
            try #require(hasTitle(back, L10n.lookup("aide.back")))
            let previous = try #require(node(back)?.accessibilityFrame?())
            #expect(bounds.contains(previous) && abs(previous.midY - front.midY) < 3 && !previous.intersects(front))
            #expect(rtl ? previous.midX > bounds.midX : previous.midX < bounds.midX)
        } else {
            #expect(node(back) == nil && node(name) == nil)
        }
    }

    private func hasTitle(_ id: String, _ text: String) -> Bool {
        guard let element = node(id) else { return false }
        return element.accessibilityLabel?() == text || element.accessibilityTitle?() == text
    }

    private func press(_ id: String) throws {
        let control = try #require(node(id), "Missing \(id)")
        try #require(control.isAccessibilityEnabled?() == true && control.accessibilityPerformPress?() == true, "\(id)")
    }

    private func node(_ id: String) -> AnyObject? {
        guard let host = panel.contentView else { return nil }
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 20, y: 20)))
        var queue: [AnyObject] = [host]
        var seen = Set<ObjectIdentifier>()
        while let item = queue.popLast(), seen.count < 1_000 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            if item.accessibilityIdentifier?() == id { return item }
            queue += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return nil
    }

    private func wait(transition: Bool = false, at location: Testing.SourceLocation = #_sourceLocation,
                      until ready: () -> Bool) async throws {
        panel.contentView?.layoutSubtreeIfNeeded()
        if transition { try await Task.sleep(for: .milliseconds(300)) }
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(40))
            panel.contentView?.layoutSubtreeIfNeeded()
            if ready() { return }
        }
        panel.diagnose(location) { self.node($0) != nil }
        try? capture("timeout-\(location.line)")
        try #require(ready(), "Unsettled \(folder.lastPathComponent), submitted=\(requests.count)", sourceLocation: location)
    }

    private func capture(_ stage: String) throws {
        try #require(panel.alphaValue == 0 && panel.ignoresMouseEvents && panel.attachedSheet == nil)
        let host = try #require(panel.contentView)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: folder.appending(path: stage + ".png"), options: .withoutOverwriting)
    }
}

@MainActor protocol AideWindowReceiving: AnyObject {
    func receive(_ setup: AideSetup) throws -> Data
}

final class AideWindowTransport: URLProtocol, @unchecked Sendable {
    @MainActor static weak var screen: (any AideWindowReceiving)?

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.protocolClasses = [AideWindowTransport.self]
        return URLSession(configuration: config)
    }

    @MainActor static func peer(_ session: URLSession) throws -> Workspace {
        let workspace = Workspace(preview: true)
        try #require(workspace.isPreview)
        let server = try ServerClient.$testSession.withValue(session) {
            try ServerClient(endpoint: ServerEndpoint("http://127.0.0.1:52461"),
                             credential: .init(token: "synthetic", deviceID: UUID()),
                             requests: ConnectionRequests(revoked: {}))
        }
        workspace.previewPeer(server, cursor: SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0))
        try #require(workspace.currentWorkspaceID != nil && ChatSession(workspace) != nil)
        workspace.state = AppState()
        workspace.state.inputPolicyVersion = AppState.currentInputPolicy
        workspace.state.supportsAide = true
        return workspace
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private struct Delivery: Sendable {
        let transport: AideWindowTransport
        @MainActor func run() {
            do { try transport.deliver() }
            catch { transport.client?.urlProtocol(transport, didFailWithError: error) }
        }
    }

    override func startLoading() {
        let delivery = Delivery(transport: self)
        Task { @MainActor in delivery.run() }
    }

    @MainActor private func deliver() throws {
        guard let screen = Self.screen, let url = request.url, request.httpMethod == "POST",
              url.absoluteString == "http://127.0.0.1:52461/api/v1/aide",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic" else {
            Issue.record("Unexpected request during Aide setup")
            throw ServerError.invalidAddress
        }
        let data = try screen.receive(AppJSON.decoder().decode(AideSetup.self, from: body()))
        let reply = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() throws -> Data {
        if let bytes = request.httpBody { return bytes }
        let stream = try #require(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while bytes.count < 8192 {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count == 0 { return bytes }
            guard count > 0 else { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        throw ServerError.invalidResponse
    }
}
#endif
