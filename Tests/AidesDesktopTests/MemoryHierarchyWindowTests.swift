#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// The window uses the normal authenticated read path. The entire ephemeral
/// session terminates here, including any unexpected request during editing.
private final class MemoryWindowTransport: URLProtocol, @unchecked Sendable {
    static let coding = Area(name: "Coding", icon: .book, sortOrder: 0)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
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
        let folder = try #require(Self.output)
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
                    let peer = try ServerClient.$testSession.withValue(session) {
                        ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53841"),
                                     credential: .init(token: zh ? "fixture-zh" : "fixture-en", deviceID: UUID()),
                                     requests: ConnectionRequests(revoked: {}))
                    }
                    workspace.previewPeer(peer, cursor: .init(workspaceID: UUID(), generation: UUID(), position: 0))
                    try #require(workspace.deviceID != nil)
                    for scope in [ContextScope.area(empty.id), .global] {
                        try await exercise(workspace, scope: scope, prefs: preferences, theme: theme,
                                           narrow: narrow, zh: zh, folder: folder)
                    }
                }
            }
        }
    }

    private func exercise(_ workspace: Workspace, scope: ContextScope, prefs: UserDefaults,
                          theme: DesktopTheme, narrow: Bool, zh: Bool, folder: URL) async throws {
        let size = CGSize(width: narrow ? 336 : 796, height: 548)
        let type = DesktopTypography(ui: narrow ? 20 : 13)
        let page = MemorySettingsView(workspace: workspace, initial: scope)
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

        try await settle { control("memory-add") != nil }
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
