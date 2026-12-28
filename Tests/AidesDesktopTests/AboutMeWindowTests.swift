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
    static let zone = Mutex(AboutMeValue())
    static let nameReads = Mutex(0)
    static let device = UUID(), workspace = UUID(), chat = UUID()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    private func body() throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { throw ServerError.invalidResponse }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating:0,count:1024)
        while data.count < 8192 {
            let n = stream.read(&buffer,maxLength:1024)
            if n == 0 { return data }
            guard n > 0 else { break }
            data.append(contentsOf:buffer.prefix(n))
        }
        throw ServerError.invalidResponse
    }
    override func startLoading() {
        do {
            guard let url = request.url, url.host == "127.0.0.1", url.port == 53843 else { throw ServerError.invalidResponse }
            let token = request.value(forHTTPHeaderField: "Authorization")
            // The paired workspace has two read-only long polls. Keep both open until teardown.
            if token == "Bearer find-zh", request.httpMethod == "GET",
               ["/api/v1/sync/changes", "/api/v1/reply-preview"].contains(url.path) { return }
            let old = token?.hasPrefix("Bearer old") == true && url.path.hasSuffix("/preferences")
            let response = try #require(HTTPURLResponse(url: url, statusCode: token == "Bearer legacy" || old ? 404 : 200,
                                                        httpVersion: nil, headerFields: nil))
            let data: Data
            if url.path.hasSuffix("/schedule-zone") {
                let saved = token == "Bearer find-zh" ? Self.zone.withLock { $0 } : AboutMeValue("Asia/Tokyo", revision: 1)
                data = try AppJSON.encoder().encode(saved)
            } else if url.path.hasSuffix("/preferred-name") {
                try #require(request.httpMethod == "GET")
                Self.nameReads.withLock { $0 += 1 }
                data = try AppJSON.encoder().encode(Self.record.withLock { $0 })
            } else if url.path.hasSuffix("/context/options") {
                var options = ContextOptions(revision: 0, items: [], supportsMessageOnly: true)
                options.supportsPreferredName = true // older host
                data = try AppJSON.encoder().encode(options)
            } else if url.path.hasSuffix("/about-me/edit") {
                let edit = try AppJSON.decoder().decode(AboutMeEdit.self, from: body())
                try #require(edit.workspace == Self.workspace)
                Self.writes.withLock { $0 += 1 }
                switch edit.action {
                case .clear:
                    try #require(edit.field == .preferredName && edit.revision == 1)
                    if token == "Bearer populated-present" { throw URLError(.networkConnectionLost) }
                    let cleared = AboutMeValue(nil, revision: 2)
                    Self.record.withLock { $0 = cleared }
                    if token != "Bearer populated" { throw URLError(.networkConnectionLost) }
                    data = try AppJSON.encoder().encode(cleared)
                case .set(let zone):
                    try #require(edit.field == .scheduleTimeZone && edit.revision == 0)
                    try #require((token == "Bearer blank" && zone == "Asia/Kolkata")
                        || (token == "Bearer find-zh" && zone == "Asia/Tokyo"))
                    let saved = AboutMeValue(zone, revision: 1)
                    Self.zone.withLock { $0 = saved }
                    if token == "Bearer blank" { throw URLError(.networkConnectionLost) }
                    data = try AppJSON.encoder().encode(saved)
                }
            } else if url.path.hasSuffix("/preferences") {
                var value = AboutMe(workspace: Self.workspace)
                value.scheduleTimeZone = Self.zone.withLock { $0 }
                value.preferredName = Self.record.withLock { $0 }
                if value.preferredName.revision > 0 {
                    value.scheduleTimeZone = .init("Asia/Tokyo", revision: 1)
                }
                data = try AppJSON.encoder().encode(WorkspacePreferences(value))
            } else {
                Issue.record("Unexpected synthetic request: \(request.httpMethod ?? "?") \(url.lastPathComponent)")
                throw ServerError.invalidResponse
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
            for mode in ["find-zh","blank","blank-zh","populated","populated-zh","legacy","old","old-empty-zh",
                         "populated-lost-zh","populated-present","old-lost","offline","offline-zh",
                         "sources","cloud","clock","changed","cleared","cleared-zh"] {
                AboutMeTransport.writes.withLock { $0 = 0 }
                AboutMeTransport.zone.withLock { $0 = AboutMeValue() }
                let populated = mode.hasPrefix("populated")
                let clearLocally = ["populated","populated-lost-zh","populated-present","old-lost"].contains(mode)
                AboutMeTransport.record.withLock {
                    $0 = populated || mode == "old" || mode == "old-lost" ? AboutMeValue("Orchid-兰", revision: 1)
                        : mode == "changed" ? AboutMeValue("Juniper", revision: 2)
                        : mode.hasPrefix("cleared") ? AboutMeValue(nil, revision: 2) : AboutMeValue()
                }
                AboutMeTransport.nameReads.withLock { $0 = 0 }
                let zh = mode.hasSuffix("-zh") || mode == "sources"
                let search = mode == "find-zh"
                let narrow = zh && !search
                locale.language = zh ? .simplifiedChinese : .english
                let prefsDomain = UserDefaults.argumentDomain
                let defaults = UserDefaults.standard
                let saved = defaults.volatileDomain(forName: prefsDomain)
                var arguments = saved
                arguments["aides.language"] = locale.language.rawValue
                defaults.setVolatileDomain(arguments, forName: prefsDomain)
                defer { defaults.setVolatileDomain(saved, forName: prefsDomain) }
                let workspace = Workspace(preview: !search)
                defer { if search { workspace.stopTestPeer() } }
                if search {
                    workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
                    try ServerClient.$testSession.withValue(session) {
                        let peer = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:53843"),
                            credential: .init(token: mode, deviceID: AboutMeTransport.device))
                        let initial = SyncBootstrap(state: AppState(), cursor: .init(workspaceID: AboutMeTransport.workspace,
                            generation: UUID(), position: 0), progress: [])
                        try workspace.activateLoopbackPeer(initial, using: peer, local: false)
                        workspace.files.stop()
                    }
                    try #require(!workspace.isPreview && ChatSession(workspace) != nil)
                } else if !mode.hasPrefix("offline") {
                    let peer = try ServerClient.$testSession.withValue(session) {
                        ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53843"),
                                     credential: .init(token: mode, deviceID: AboutMeTransport.device), requests: ConnectionRequests(revoked: {}))
                    }
                    workspace.previewPeer(peer, cursor: .init(workspaceID: AboutMeTransport.workspace, generation: UUID(), position: 0))
                } else { workspace.connectionError = "Offline" }
                let clock = ClockProbe()
                let root: AnyView
                if search {
                    root = AnyView(SearchFixture(workspace: workspace))
                } else if ["sources","cloud"].contains(mode) {
                    let model = try #require(workspace.state.chatModels.first { $0.kind.isLocal == (mode != "cloud") })
                    var chat = Chat(title: "Workshop", role: .task, id: AboutMeTransport.chat)
                    chat.modelID = model.id
                    workspace.state.chats = [chat]
                    let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
                    workspace.chatRoutesSeen[chat.id] = target.route
                    root = AnyView(ChatContextPicker(workspace: workspace, chat: chat, model: model, target: target, consume: { _ in }))
                } else if mode == "changed" || mode.hasPrefix("cleared") {
                    root = AnyView(AboutMeSourceSheet(workspace: workspace, revision: 1))
                } else if mode == "clock" {
                    root = AnyView(ClockFixture(workspace: workspace, probe: clock))
                } else {
                    root = AnyView(VStack(alignment: .leading) {
                        DesktopSectionHeader(SettingsPane.aboutMe.title).padding(16)
                        Divider()
                        AboutMeSettings(workspace: workspace)
                    })
                }
                let type = DesktopTypography(ui: narrow ? 20 : 15)
                let size = search ? CGSize(width: 1160, height: 780) : CGSize(width: narrow ? 390 : 740, height: narrow ? 860 : 710)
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
                @MainActor func chooseZone(_ zone: String) async throws {
                    try await press("about-edit-scheduleTimeZone")
                    _ = try control("zone-select")
                    try capture("editing-" + mode)
                    try await press("zone-select")
                    let panel = try #require(window.childWindows?.first { $0 is DesktopPickerPanel })
                    let rows = try #require(panel.contentView?.accessibilityChildren() as? [DesktopPickerButton])
                    let choice = try #require(rows.first { $0.accessibilityLabel() == zone })
                    try #require(choice.accessibilityPerformPress())
                    try await settle()
                    try #require(control("about-save").isAccessibilityEnabled?() == true)
                }
                try capture(mode)
                #expect(find("about-name-input") == nil && find("about-edit-preferredName") == nil)
                #expect(find("name-review") == nil && find("name-local-draft") == nil)
                @MainActor func checkNotice(_ expected: String, inline: Bool = true) throws {
                    let node = try control(inline ? "about-name-notice" : "about-notice")
                    let labels = [node.accessibilityLabel?(), node.accessibilityTitle?(),
                                  (node.accessibilityValue?() as Any?) as? String].compactMap { $0 }
                    #expect(labels.contains(expected))
                }
                if search {
                    _ = try control("settings-search")
                    try #require(find("about-edit-scheduleTimeZone") == nil)
                    @MainActor func editable(_ node: NSView) -> NSTextField? {
                        if let field = node as? NSTextField, field.isEditable { return field }
                        for child in node.subviews {
                            if let field = editable(child) { return field }
                        }
                        return nil
                    }
                    let field = try #require(editable(view))
                    try #require(window.makeFirstResponder(field))
                    let editor = try #require(field.currentEditor() as? NSTextView)
                    let term = "工作区默认时区"
                    editor.insertText(term, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                    try await settle()
                    try #require(editor.string == term && find("settings-pane-general") == nil)
                    try capture("search-result")
                    try await press("settings-pane-" + SettingsPane.aboutMe.rawValue)
                    try #require(find("about-view-name") == nil)
                    try await chooseZone("Asia/Tokyo")
                    try await press("about-save")
                    try #require(AboutMeTransport.zone.withLock { $0 } == AboutMeValue("Asia/Tokyo", revision: 1))
                    try #require(find("about-save") == nil)
                    _ = try control("about-edit-scheduleTimeZone")
                    try capture("search-saved")
                    // The new editor must load the same host value the settings page just saved.
                    view.rootView = hosted(AnyView(ClockFixture(workspace: workspace, probe: clock).id(UUID())))
                    try await settle()
                    try capture("search-clock")
                }
                if mode == "sources" || mode == "cloud" {
                    _ = try control("chat-context-use-once")
                    #expect(workspace.turnSelections.isEmpty)
                } else if mode == "clock" || search {
                    let prefix = search ? "search-" : ""
                    _ = try control("schedule-civil-time")
                    try clock.verify(zone: "Asia/Tokyo", revision: 1, next: "2027-01-06T00:00:00Z")
                    try await press("schedule-device-zone")
                    try clock.verify(zone: "America/Los_Angeles", revision: nil, next: "2027-01-06T17:00:00Z")
                    try capture(prefix + "clock-override")
                    let fresh = ClockProbe()
                    view.rootView = hosted(AnyView(ClockFixture(workspace: workspace, probe: fresh).id(UUID())))
                    try await settle()
                    _ = try control("schedule-civil-time")
                    try fresh.verify(zone: "Asia/Tokyo", revision: 1, next: "2027-01-06T00:00:00Z")
                    try clock.verify(zone: "America/Los_Angeles", revision: nil, next: "2027-01-06T17:00:00Z")
                    try capture(prefix + "clock-next")
                } else if mode == "old-empty-zh" {
                    #expect(AboutMeTransport.nameReads.withLock { $0 } == 0)
                    try await press("about-view-name")
                    try checkNotice("没有已存称呼。")
                    #expect(AboutMeTransport.nameReads.withLock { $0 } == 1)
                    #expect(find("about-saved-name") == nil && find("about-clear-name") == nil)
                    try capture("checked-empty-zh")
                } else if populated || mode == "old" || mode == "old-lost" {
                    _ = try control("about-edit-scheduleTimeZone")
                    #expect(AboutMeTransport.nameReads.withLock { $0 } == 0)
                    #expect(find("about-saved-name") == nil && find("about-clear-name") == nil)
                    try await press("about-view-name")
                    _ = try control("about-saved-name")
                    _ = try control("about-clear-name")
                    #expect(AboutMeTransport.nameReads.withLock { $0 } == 1)
                    try capture("revealed-" + mode)
                    if clearLocally {
                        for confirm in mode == "populated" ? [false, true] : [true] {
                            try await press("about-clear-name")
                            #expect(AboutMeTransport.writes.withLock { $0 } == 0)
                            let alert = try #require(window.attachedSheet)
                            let label = confirm ? (zh ? "清除称呼" : "Clear saved name") : L10n.text("Cancel")
                            let content = try #require(alert.contentView)
                            content.layoutSubtreeIfNeeded()
                            _ = content.accessibilityHitTest(alert.convertPoint(toScreen: .init(x: 24, y: 24)))
                            if !confirm, let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                                content.cacheDisplay(in: content.bounds, to: bitmap)
                                try bitmap.representation(using: .png, properties: [:])?.write(to: output.appending(path: "clear-confirm.png"))
                            }
                            var pending: [AnyObject] = [alert, content]
                            var seen = Set<ObjectIdentifier>()
                            var labels = [String]()
                            var pressed = false
                            while let node = pending.popLast(), seen.count < 500 {
                                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                                if let button = node as? NSButton, button.title == label, button.isEnabled {
                                    button.performClick(nil)
                                    pressed = true
                                    break
                                }
                                let caption = [node.accessibilityLabel?(), node.accessibilityTitle?(),
                                               (node.accessibilityValue?() as Any?) as? String].compactMap { $0 }
                                labels.append(contentsOf: caption)
                                if caption.contains(label), node.accessibilityPerformPress?() == true { pressed = true; break }
                                if let view = node as? NSView { pending += view.subviews }
                                pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                            }
                            try #require(pressed, "Could not press \(label) in synthetic sheet \(labels)")
                            try await settle()
                            if !confirm {
                                #expect(AboutMeTransport.writes.withLock { $0 } == 0)
                                _ = try control("about-saved-name")
                            }
                        }
                    } else {
                        // Clear on a second device while the current view is open.
                        AboutMeTransport.record.withLock { $0 = AboutMeValue(nil, revision: 2) }
                        workspace.state.revision += 1
                    }
                    try await settle()
                    #expect(find("about-saved-name") == nil && find("about-clear-name") == nil)
                    if mode == "populated-present" {
                        try checkNotice("A name is still saved on the workspace host. Review it before clearing again.")
                        _ = try control("about-view-name")
                    } else {
                        if populated { #expect(find("about-view-name") == nil) }
                        if mode == "populated-lost-zh" { try checkNotice("主机上已无称呼，无需再次清除。", inline: false) }
                        if mode == "old-lost" {
                            try checkNotice("The host has no saved name. No need to clear it again.")
                            #expect(AboutMeTransport.nameReads.withLock { $0 } == 2)
                        }
                    }
                    _ = try control("about-edit-scheduleTimeZone")
                    try capture("after-clear-" + mode)
                } else if mode.hasPrefix("blank") {
                    #expect(find("about-view-name") == nil && AboutMeTransport.nameReads.withLock { $0 } == 0)
                    try await chooseZone("Asia/Kolkata")
                    if zh {
                        AboutMeTransport.zone.withLock { $0 = .init("Asia/Kolkata", revision: 1) }
                        workspace.state.revision += 1
                    } else {
                        workspace.connectionError = "Offline"
                        try await settle()
                        try capture("interrupted")
                        workspace.connectionError = nil
                        try await settle()
                        try #require(control("about-save").isAccessibilityEnabled?() == true)
                        try capture("restored")
                        try await press("about-save")
                    }
                    try await settle()
                    _ = try control("about-notice")
                    #expect(find("about-save") == nil && find("about-keep-draft") == nil)
                    try capture("matched-" + mode)
                } else if mode.hasPrefix("cleared") {
                    #expect(find("about-clear-name") == nil && find("about-view-name") == nil)
                } else if mode == "changed" {
                    _ = try control("about-saved-name")
                    _ = try control("about-clear-name")
                }
                #expect(AboutMeTransport.writes.withLock { $0 } == ((mode == "blank" || clearLocally || search) ? 1 : 0))
                if search { #expect(AboutMeTransport.nameReads.withLock { $0 } == 0) }
            }
        }
    }
    private struct SearchFixture: View {
        let workspace: Workspace
        @State private var pane = SettingsPane.general
        var body: some View {
            SettingsOverlay(workspace: workspace, updates: DesktopUpdates(), pane: $pane,
                lease: WorkspaceRouteLease(workspace), screen: CGSize(width: 1280, height: 900),
                localModels: LocalModelLibrary(), setupDeparture: .constant(nil)) { _ in
                Issue.record("Settings exited before the time zone was saved")
            }
            .buttonStyle(.desktopFlat)
        }
    }

    @MainActor @Observable fileprivate final class ClockProbe {
        let anchor = ISO8601DateFormatter().date(from: "2027-01-05T12:00:00Z")!
        var draft: ScheduleDraft = {
            var value = ScheduleDraft()
            value.setTime("09:00")
            return value
        }()
        func verify(zone: String, revision: Int?, next: String) throws {
            try #require(draft.ready && draft.zoneID == zone)
            #expect(draft.sourceRevision == revision && draft.fromProfile == (revision != nil))
            #expect(draft.hhmm == "09:00")
            let instant = try #require(draft.preview(weekday: 4, after: anchor))
            #expect(ISO8601DateFormatter().string(from: instant) == next)
        }
    }

    private struct ClockFixture: View {
        let workspace: Workspace
        @Bindable var probe: ClockProbe
        var body: some View {
            Form {
                Section {
                    ScheduleEditorClock(workspace: workspace, device: TimeZone(identifier: "America/Los_Angeles")!, draft: $probe.draft)
                    if let next = probe.draft.preview(weekday: 4, after: probe.anchor), let zone = probe.draft.zoneID {
                        SettingsDetail("First run after Jan 5, 2027", value: AutomationPresentation.timestamp(
                            Int(next.timeIntervalSince1970), zone: zone, local: TimeZone(identifier: "America/Los_Angeles")!))
                    }
                } header: { DesktopSectionHeader("Schedule") }
            }.formStyle(.desktopSettings)
        }
    }
}
#endif
