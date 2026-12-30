#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Only this process's synthetic panel is rendered. No global keyboard,
/// screen capture, or external provider is used. Run in a dedicated process.
@MainActor @Suite(.serialized)
struct AreaChangeWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AREA_CHANGE_WINDOWS"] != nil))
    func reviewAndRemoveChange() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_AREA_CHANGE_WINDOWS"])
        try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: path))
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let defaults = UserDefaults.standard, key = UserDefaults.argumentDomain
        let prior = defaults.volatileDomain(forName: key)
        defer { defaults.setVolatileDomain(prior, forName: key) }
        for language in [AppLanguage.simplifiedChinese, .english] {
            var domain = prior
            domain["aides.language"] = language.rawValue
            defaults.setVolatileDomain(domain, forName: key)
            let name = "synthetic.area-change." + UUID().uuidString
            let preferences = try #require(UserDefaults(suiteName: name))
            defer { preferences.removePersistentDomain(forName: name) }
            let localization = DesktopLocalization(preferences: preferences)
            localization.language = language
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DraftTransport.self]
            config.urlCache = nil
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            try await DesktopLocalization.$shared.withValue(localization) {
                try await ServerClient.$testSession.withValue(session) {
                    try await exercise(in: directory, settings: preferences, zh: language == .simplifiedChinese)
                }
            }
        }
    }

    private func exercise(in directory: URL, settings: UserDefaults, zh: Bool) async throws {
        let here = Area(name: zh ? "筹备" : "Planning", icon: .folder, sortOrder: 0)
        let owner = Area(name: zh ? "场地" : "Venue", icon: .briefcase, sortOrder: 1)
        let first = Chat(title: zh ? "协调" : "Coordination", role: .task, areaID: owner.id)
        var second = Chat(title: first.title, role: .task, areaID: owner.id)
        second.messages = [Message("Not part of the request", role: .user, now: Date(timeIntervalSince1970: 1_760_765_400))]
        var state = AppState()
        state.inputPolicyVersion = AppState.currentInputPolicy
        let connection = CloudPreviewData.save(.openAIKey, to: &state)
        try #require(state.enableCloudConnection(connection) == true)
        let model = try #require(state.chatModels.first { $0.connectionID == connection })
        var chat = Chat(title: here.name, role: .task, areaID: here.id)
        chat.modelID = model.id
        state.areas = [here, owner]
        state.chats = [chat, first, second]
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer() }
        try workspace.activateTestPeer(.init(state: state, cursor: cursor, progress: []), device: UUID())
        workspace.files.stop()
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        workspace.chatRoutesSeen[chat.id] = target.route
        var options = ContextOptions(revision: 5, items: [], supportsWorkspaceSearch: true)
        options.areaChangeVersion = 1

        let panel = NSPanel(contentRect: .init(x: 0, y: 0, width: 390, height: 800),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0
        panel.appearance = NSAppearance(named: zh ? .aqua : .darkAqua)
        defer { panel.close() }
        let scheme: ColorScheme = zh ? .light : .dark
        let type = DesktopTypography(ui: DesktopTypography.uiRange.upperBound,
                                     content: DesktopTypography.contentRange.upperBound)
        @MainActor func show(_ content: some View) {
            panel.contentView = NSHostingView(rootView: content
                .buttonStyle(.desktopFlat).padding(14)
                .frame(width: 390, height: 800, alignment: .topLeading)
                .background(DesktopSurface.content(in: scheme))
                .desktopColors().defaultAppStorage(settings)
                .environment(\.desktopTypography, type)
                .environment(\.colorScheme, scheme)
                .environment(\.locale, L10n.locale)
                .font(type.uiFont(.body)))
            panel.orderBack(nil)
        }

        @MainActor func control(_ id: String) -> AnyObject? {
            guard let host = panel.contentView else { return nil }
            var windows: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 24, y: 24)))
            var pending: [AnyObject] = [host], seen = Set<ObjectIdentifier>()
            while let item = pending.popLast(), seen.count < 1000 {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                if item.accessibilityIdentifier?() == id { return item }
                pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return nil
        }

        @MainActor func wait(_ location: Testing.SourceLocation = #_sourceLocation, until ready: () -> Bool) async throws {
            for _ in 0..<45 {
                try await Task.sleep(for: .milliseconds(60))
                panel.contentView?.layoutSubtreeIfNeeded()
                if ready() { return }
            }
            try #require(ready(), sourceLocation: location)
        }

        @MainActor func press(_ id: String, at location: Testing.SourceLocation = #_sourceLocation) async throws {
            try await wait(location) { control(id)?.isAccessibilityEnabled?() == true }
            let button = try #require(control(id), sourceLocation: location)
            // NSSwitch can deliver a press while returning false. Subsequent
            // conditions check the actual field and staged data as well.
            _ = button.accessibilityPerformPress?()
        }

        @MainActor func edit(_ id: String, _ value: String) async throws {
            try await wait { control(id)?.isAccessibilityEnabled?() == true }
            @MainActor func field(in view: NSView) -> NSTextField? {
                if let item = view as? NSTextField, item.isEditable { return item }
                for child in view.subviews {
                    if let item = field(in: child) { return item }
                }
                return nil
            }
            let host = try #require(panel.contentView)
            let input = try #require(field(in: host))
            try #require(panel.makeFirstResponder(input))
            let editor = try #require(input.currentEditor() as? NSTextView)
            editor.insertText(value, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            try await wait { input.stringValue == value }
            panel.makeFirstResponder(nil)
        }

        @MainActor func capture(_ step: String) async throws {
            try await Task.sleep(for: .milliseconds(260))
            let host = try #require(panel.contentView)
            host.layoutSubtreeIfNeeded()
            try #require(abs(host.bounds.width - 390) < 0.5)
            let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: pixels)
            let data = try #require(pixels.representation(using: .png, properties: [:]))
            try data.write(to: directory.appending(path: (zh ? "zh-light-" : "en-dark-") + step + ".png"),
                           options: .atomic)
        }

        let stage = "area-change-stage"
        let remove = "workspace-remove-change-request"
        let operation = "area-change-operation"
        @MainActor func canStage() -> Bool? { control(stage)?.isAccessibilityEnabled?() }
        for shift in [true, false] {
            var source = WorkspaceSource(workspace: cursor.workspaceID, area: owner.id,
                                         kind: shift ? .record : .file, id: UUID(), version: 3,
                                         fingerprint: "synthetic", localOnly: false)
            source.signature = Data(repeating: 0x19, count: 32).base64EncodedString()
            let title = shift ? (zh ? "彩排" : "Rehearsal") : (zh ? "排期.txt" : "Schedule.txt")
            var hit = WorkspaceSearchHit(source: source, title: title, excerpt: "")
            hit.areaChangeAction = shift ? .shiftEvent : .rename
            var closed = 0
            show(ChatAreaChangeEditor(workspace: workspace, hit: hit, target: target, options: options,
                                      current: { true }, close: { closed += 1 }, cancel: { Issue.record("Unexpected cancel") }))
            try #require(workspace.offersChange(hit: hit, target: target, options: options))
            try await wait { canStage() == false && control(operation) != nil }
            if !shift { try await capture("unselected") }
            try await press(operation)
            let field = shift ? "area-change-minutes" : "area-change-name"
            let value = shift ? "-45" : (zh ? "彩排计划.txt" : "Rehearsal plan.txt")
            try await edit(field, value)
            // A valid parameter cannot imply even the inbox.
            try await wait { canStage() == false }
            let destination = shift ? "area-change-inbox" : "area-change-chat-" + second.id.uuidString
            try await press(destination)
            try await wait { canStage() == true }
            // Disabling an operation must discard both the argument and
            // destination. Entering it again needs two new choices.
            try await press(operation)
            try await wait { control(field) == nil && canStage() == false }
            try await press(operation)
            try await wait { control(field) != nil && canStage() == false }
            try await edit(field, value)
            try await wait { canStage() == false }
            try await press(destination)
            try await wait { canStage() == true }
            for invalid in shift ? ["0", "-721", "1.5"] : ["../plan.txt"] {
                try await edit(field, invalid)
                try await wait { canStage() == false }
            }
            try await edit(field, value)
            try await wait { canStage() == true }
            try await capture(shift ? "shift-inbox" : "rename-chat")
            try #require(workspace.turnSelections[chat.id] == nil && closed == 0)
            try await press(stage)
            try await wait { closed == 1 }
            let staged = try #require(workspace.turnSelections[chat.id])
            try #require(workspace.currentChange(in: chat.id) != nil)
            let change: AreaChange = shift ? .shiftEvent(minutes: -45) : .rename(name: value)
            #expect(staged.areaChange == change && staged.workspaceSources == [source])
            #expect(staged.handoffChatID == (shift ? nil : second.id))

            show(ChatAreaChangeBar(workspace: workspace, chat: chat, target: target, options: options))
            try await wait { control(remove)?.isAccessibilityEnabled?() == true }
            try await capture(shift ? "shift-draft" : "rename-draft")
            if !shift {
                workspace.state.chats.removeAll { $0.id == second.id }
                try await wait { workspace.currentChange(in: chat.id) == nil }
                try await capture("expired")
                #expect(workspace.turnSelections[chat.id]?.handoffChatID == second.id)
            }
            try await press(remove)
            try await wait { workspace.turnSelections[chat.id] == nil && !workspace.hasChange(in: chat.id) }
            #expect(workspace.pendingSubmission(in: chat.id) == nil && workspace.state.chats[0].messages.isEmpty)
        }
    }
}

/// All writes, including the dedicated Area endpoint, are unexpected.
/// Do not complete synthetic subscription polls during this test.
private final class DraftTransport: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        if request.httpMethod != "GET" {
            Issue.record("Selecting, staging and removing must not submit a request.")
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
        }
    }
}
#endif
