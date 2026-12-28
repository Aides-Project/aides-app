#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Synchronization
import Testing
@testable import AidesDesktop

private final class AboutMeTransport: URLProtocol, @unchecked Sendable {
    static let record = Mutex(AboutMeValue())
    static let writes = Mutex(0)
    static let readUnavailable = Mutex(false)
    static let device = UUID(), workspace = UUID(), chat = UUID()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            guard let url = request.url, url.host == "127.0.0.1", url.port == 53843 else { throw ServerError.invalidResponse }
            let token = request.value(forHTTPHeaderField: "Authorization")
            let editable = ["Bearer blank", "Bearer same-zh", "Bearer unreadable"].contains(token ?? "")
            let response = try #require(HTTPURLResponse(url: url, statusCode: token == "Bearer legacy" ? 404 : 200,
                                                        httpVersion: nil, headerFields: nil))
            let data: Data
            if url.path.hasSuffix("/about-me/edit"), editable {
                // A real write with a lost acknowledgement. The client must
                // read again, never submit a second time by itself.
                Self.writes.withLock { $0 += 1 }
                Self.record.withLock { $0 = AboutMeValue("Aurora", revision: 1) }
                Self.readUnavailable.withLock { $0 = token == "Bearer unreadable" }
                throw URLError(.networkConnectionLost)
            } else if url.path.hasSuffix("/schedule-zone") {
                guard token == "Bearer clock" else { throw ServerError.invalidResponse }
                data = try AppJSON.encoder().encode(AboutMeValue("Asia/Tokyo", revision: 1))
            } else if url.path.hasSuffix("/about-me/preferred-name") {
                if token == "Bearer failed" { throw ServerError.invalidResponse }
                let use = PreferredNameUse(workspace: Self.workspace, device: Self.device,
                                           chat: Self.chat, revision: 1, ticket: UUID())
                let preview = token == "Bearer empty" ? PreferredNamePreview(name: nil, use: nil)
                    : PreferredNamePreview(name: "Orchid-兰", use: use)
                data = try AppJSON.encoder().encode(preview)
            } else if url.path.hasSuffix("/preferred-name") {
                data = try AppJSON.encoder().encode(AboutMeValue(token == "Bearer cleared" ? nil : "Juniper", revision: 2))
            } else if url.path.hasSuffix("/context/options") {
                var options = ContextOptions(revision: 0, items: [], supportsMessageOnly: true)
                options.supportsPreferredName = true
                data = try AppJSON.encoder().encode(options)
            } else {
                let id = try #require(UUID(uuidString: url.lastPathComponent))
                var value = AboutMe(workspace: id)
                if editable {
                    if Self.readUnavailable.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
                    value.preferredName = Self.record.withLock { $0 }
                }
                if token == "Bearer populated" {
                    value.preferredName = .init("Orchid-兰", revision: 1)
                    value.scheduleTimeZone = .init("Asia/Tokyo", revision: 1)
                }
                data = try AppJSON.encoder().encode(value)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}

@MainActor struct AboutMeWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ABOUT_SCREENSHOTS"] != nil))
    func syntheticWindows() async throws {
        let output = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_ABOUT_SCREENSHOTS"]))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "about-me-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let locale = DesktopLocalization(preferences: prefs)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AboutMeTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        _ = NSApplication.shared
        var appWindows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &appWindows) != .success {
            NSApplication.shared.finishLaunching()
        }
        try await DesktopLocalization.$shared.withValue(locale) {
            for mode in ["blank","same-zh","unreadable","populated","legacy","offline","sources","cloud","clock","empty","failed","changed","cleared"] {
                AboutMeTransport.writes.withLock { $0 = 0 }
                AboutMeTransport.record.withLock { $0 = AboutMeValue() }
                AboutMeTransport.readUnavailable.withLock { $0 = false }
                let zh = ["populated","offline","sources","same-zh"].contains(mode)
                let narrow = mode == "populated" || mode == "same-zh"
                locale.language = zh ? .simplifiedChinese : .english
                let prefsDomain = UserDefaults.argumentDomain
                let defaults = UserDefaults.standard
                let saved = defaults.volatileDomain(forName: prefsDomain)
                var arguments = saved
                arguments["aides.language"] = locale.language.rawValue
                defaults.setVolatileDomain(arguments, forName: prefsDomain)
                defer { defaults.setVolatileDomain(saved, forName: prefsDomain) }
                let workspace = Workspace(preview: true)
                try #require(workspace.isPreview)
                if mode != "offline" {
                    let peer = try ServerClient.$testSession.withValue(session) {
                        ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53843"),
                                     credential: .init(token: mode, deviceID: AboutMeTransport.device), requests: ConnectionRequests(revoked: {}))
                    }
                    workspace.previewPeer(peer, cursor: .init(workspaceID: AboutMeTransport.workspace, generation: UUID(), position: 0))
                } else { workspace.connectionError = "Offline" }
                let root: AnyView
                if ["sources","cloud","empty","failed"].contains(mode) {
                    let model = try #require(workspace.state.chatModels.first { $0.kind.isLocal == (mode != "cloud") })
                    var chat = Chat(title: "Workshop", role: .task, id: AboutMeTransport.chat)
                    chat.modelID = model.id
                    workspace.state.chats = [chat]
                    let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
                    workspace.chatRoutesSeen[chat.id] = target.route
                    root = AnyView(ChatContextPicker(workspace: workspace, chat: chat, model: model, target: target, consume: { _ in }))
                } else if mode == "changed" || mode == "cleared" {
                    root = AnyView(AboutMeSourceSheet(workspace: workspace, revision: 1))
                } else if mode == "clock" {
                    root = AnyView(ClockFixture(workspace: workspace))
                } else {
                    root = AnyView(VStack(alignment: .leading) {
                        DesktopSectionHeader(SettingsPane.aboutMe.title).padding(16)
                        Divider()
                        AboutMeSettings(workspace: workspace) { _ in }
                    })
                }
                let type = DesktopTypography(ui: narrow ? 20 : 15)
                let size = CGSize(width: narrow ? 390 : 740, height: narrow ? 860 : 710)
                @MainActor func hosted(_ content: AnyView) -> AnyView {
                    AnyView(content.frame(width: size.width, height: size.height)
                    .background(DesktopTheme.sunlitIsle.palette(dark: narrow).surface.color)
                    .desktopColors().defaultAppStorage(prefs).environment(\.desktopTypography, type)
                    .environment(\.colorScheme, narrow ? .dark : .light).environment(\.locale, L10n.locale)
                    .font(type.uiFont(.body)))
                }
                let view = NSHostingView(rootView: hosted(root))
                let window = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled,.nonactivatingPanel],
                                     backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.appearance = NSAppearance(named: narrow ? .darkAqua : .aqua)
                window.contentView = view
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                window.orderBack(nil)
                try await Task.sleep(for: .milliseconds(450))
                view.layoutSubtreeIfNeeded()
                #expect(view.bounds.size == size)
                @MainActor func capture(_ name: String) throws {
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    try #require(image.representation(using: .png, properties: [:])).write(to: output.appending(path: name + ".png"))
                }
                @MainActor func find(_ id: String) -> AnyObject? {
                    var windows: CFTypeRef?
                    _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
                    _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 22, y: 22)))
                    var pending: [AnyObject] = [view], seen = Set<ObjectIdentifier>()
                    var result: AnyObject?
                    while let node = pending.popLast(), seen.count < 1000 {
                        guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                        if node.accessibilityIdentifier?() == id {
                            result = node
                            break
                        }
                        pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                    }
                    return result
                }
                @MainActor func control(_ id: String) throws -> AnyObject {
                    try #require(find(id), "Missing control: \(id)")
                }
                @MainActor func checkNotice(_ expected: String) throws {
                    let element = try control("about-notice")
                    let labels = [element.accessibilityLabel?(), element.accessibilityTitle?(),
                                  (element.accessibilityValue?() as Any?) as? String].compactMap { $0 }
                    #expect(labels.contains(expected))
                }
                @MainActor func settle() async throws {
                    try await Task.sleep(for: .milliseconds(380))
                    view.layoutSubtreeIfNeeded()
                }
                @MainActor func press(_ id: String) async throws {
                    let node = try control(id)
                    try #require(node.isAccessibilityEnabled?() != false && node.accessibilityPerformPress?() == true,
                                 "Expected an accessible button: \(id)")
                    try await settle()
                }
                @MainActor func enter() throws {
                    let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, characters: "\r",
                        charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
                    window.sendEvent(event)
                }
                try capture(mode)
                if mode == "sources" {
                    try await press("name-review")
                    try capture("selected")
                    try await press("chat-context-use-once")
                    #expect(workspace.nameDrafts.contains(AboutMeTransport.chat))
                } else if mode == "empty" || mode == "failed" {
                    try await press("name-review")
                    try enter()
                    try await settle()
                    let confirm = try control("chat-context-use-once")
                    #expect(confirm.isAccessibilityEnabled?() == false && workspace.turnSelections.isEmpty)
                    try capture(mode)
                } else if mode == "clock" {
                    _ = try control("schedule-civil-time")
                } else if ["blank","same-zh","unreadable"].contains(mode) {
                    try await press("about-edit-preferredName")
                    if mode == "blank" { try capture("editing") }
                    @MainActor func inputs(in node: NSView) -> [NSTextField] {
                        if let field = node as? NSTextField, field.isEditable { return [field] }
                        return node.subviews.flatMap { inputs(in: $0) }
                    }
                    @MainActor func typeName(_ value: String) async throws {
                        let field = try #require(inputs(in: view).first)
                        try #require(window.makeFirstResponder(field))
                        let editor = try #require(field.currentEditor() as? NSTextView)
                        editor.insertText(value, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                        try await settle()
                    }
                    try await typeName("Aurora")
                    let save = try control("about-save")
                    try #require(save.isAccessibilityEnabled?() == true)
                    if zh {
                        // A second device can reach the same value without this editor ever saving.
                        AboutMeTransport.record.withLock { $0 = .init("Aurora", revision: 1) }
                        workspace.state.revision += 1
                        try await settle()
                        try checkNotice("当前值已一致，无需再次保存。")
                        #expect(inputs(in: view).isEmpty && find("about-keep-draft") == nil)
                        try capture("matched-zh")
                        AboutMeTransport.record.withLock { $0 = .init("Birch", revision: 2) }
                        workspace.state.revision += 1
                        try await settle()
                        #expect(find("about-notice") == nil)
                        #expect(AboutMeTransport.writes.withLock { $0 } == 0)
                        continue
                    }
                    if mode == "blank" {
                        workspace.connectionError = "Offline"
                        try await settle()
                        try capture("interrupted")
                        workspace.connectionError = nil
                        try await settle()
                        let restored = try #require(inputs(in: view).first)
                        #expect(restored.stringValue == "Aurora")
                        try capture("restored")
                    }
                    try await press("about-save")
                    if mode == "unreadable" {
                        try capture("unconfirmed")
                        try checkNotice("Save not confirmed. Check the latest value before retrying.")
                        #expect(AboutMeTransport.writes.withLock { $0 } == 1)
                        AboutMeTransport.readUnavailable.withLock { $0 = false }
                        try await press("about-read-retry")
                    }
                    try checkNotice("Your draft matches the value on the host. No need to save again.")
                    try capture(mode == "blank" ? "matched" : "matched-retry")
                    #expect(inputs(in: view).isEmpty, "Matching host readback should close the editor.")
                    #expect(find("about-keep-draft") == nil && find("about-save") == nil)
                    #expect(AboutMeTransport.writes.withLock { $0 } == 1)
                    if mode == "unreadable" { continue }
                    try await press("about-edit-preferredName")
                    try await typeName("Dawn")
                    AboutMeTransport.record.withLock { $0 = .init("Briar", revision: 2) }
                    workspace.state.revision += 1
                    try await settle()
                    try capture("conflict")
                    try await press("about-keep-draft")
                    #expect(inputs(in: view).first?.stringValue == "Dawn")
                    AboutMeTransport.record.withLock { $0 = .init(nil, revision: 3) }
                    workspace.state.revision += 1
                    try await settle()
                    try capture("deleted")
                    #expect(inputs(in: view).isEmpty)
                    #expect(AboutMeTransport.writes.withLock { $0 } == 1)
                }
            }
        }
    }
    private struct ClockFixture: View {
        let workspace: Workspace
        @ViewState var draft: ScheduleDraft = {
            var value = ScheduleDraft()
            value.setTime("09:00")
            return value
        }()
        var body: some View {
            Form {
                Section {
                    ScheduleEditorClock(workspace: workspace, device: TimeZone(identifier: "America/Los_Angeles")!, draft: $draft)
                    if let next = draft.preview(weekday: 4), let zone = draft.zoneID {
                        let _ = #expect(zone == "Asia/Tokyo" && draft.sourceRevision == 1 && draft.hhmm == "09:00")
                        SettingsDetail("First run if enabled now", value: AutomationPresentation.timestamp(
                            Int(next.timeIntervalSince1970), zone: zone, local: TimeZone(identifier: "America/Los_Angeles")!))
                    }
                } header: { DesktopSectionHeader("Schedule") }
            }.formStyle(.desktopSettings)
        }
    }
}
#endif
