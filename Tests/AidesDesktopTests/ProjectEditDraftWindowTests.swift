#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ProjectEditDraftWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PROJECT_PARITY_EVIDENCE"] != nil))
    func pairedAuthorCanDraftBeforeSelectionButCannotPreviewWithoutAccess() async throws {
        _ = NSApplication.shared
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_PROJECT_PARITY_EVIDENCE"])
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "test.project.edit.draft." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: defaults)
        // SwiftUI layout callbacks can run outside the test's TaskLocal.
        // Set only the test process's volatile arguments, never saved prefs.
        let key = UserDefaults.argumentDomain
        let original = UserDefaults.standard.volatileDomain(forName: key)
        try await DesktopLocalization.$shared.withValue(language) {
            for paired in [false, true] {
                // The argument domain also overrides named suites. Scope it to this window.
                let target: AppLanguage = paired ? .simplifiedChinese : .english
                let args = original.merging(["aides.language": target.rawValue]) { _, new in new }
                UserDefaults.standard.setVolatileDomain(args, forName: key)
                defer { UserDefaults.standard.setVolatileDomain(original, forName: key) }
                language.language = target
                #expect(language.language == target)
                let host = UUID(), peer = UUID()
                let workspace = Workspace(preview: true)
                let requester = paired ? peer : host
                workspace.previewConnection(.init(mode: paired ? .remote("https://peer.example.invalid") : .local))
                workspace.deviceID = requester
                workspace.files.board.host = host
                workspace.files.board.profiles = [.init(host, alias: "Studio", enabled: false),
                                                   .init(peer, alias: "Laptop", enabled: false)]
                let type = DesktopTypography(ui: paired ? 18 : 14)
                let root = ChatProjectEditProposal(workspace: workspace, project: UUID(), area: UUID(), run: UUID(),
                    binding: UUID(), device: requester, drafts: [], preview: { _ in Issue.record("Unselected preview") })
                    .padding(16).frame(width: paired ? 460 : 700)
                    .desktopUIFont(.body).buttonStyle(.desktopFlat)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.desktopTypography, type)
                    .environment(\.colorScheme, paired ? .dark : .light)
                let view = NSHostingView(rootView: root)
                let window = NSWindow(contentRect: .init(origin: .zero, size: view.fittingSize),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: paired ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                window.contentView = view
                window.orderBack(nil)
                defer { window.close() }
                let app = AXUIElementCreateApplication(getpid())
                var windows: CFTypeRef?
                if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
                    NSApplication.shared.finishLaunching()
                }

                @MainActor func control(_ name: String) async throws -> AnyObject {
                    let until = ContinuousClock.now + .seconds(4)
                    repeat {
                        try await Task.sleep(for: .milliseconds(80))
                        view.layoutSubtreeIfNeeded()
                        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                        _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
                        var pending: [AnyObject] = [view]
                        var visited = Set<ObjectIdentifier>()
                        while let item = pending.popLast(), visited.count < 500 {
                            guard visited.insert(ObjectIdentifier(item)).inserted else { continue }
                            if item.accessibilityIdentifier?() == name { return item }
                            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                        }
                    } while ContinuousClock.now < until
                    Issue.record("Missing control \(name)")
                    throw ServerError.invalidResponse
                }

                if paired { _ = try await control("project-edits-request-file") }
                let add = try await control("project-edits-add-file")
                try #require(add.accessibilityPerformPress?() == true)
                try await Task.sleep(for: .milliseconds(200))
                window.setContentSize(view.fittingSize)
                view.layoutSubtreeIfNeeded()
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
                let name = paired ? "讨论稿.md" : "proposal.md"
                editor.insertText(name, replacementRange: NSRange(location: 0, length: 0))
                window.makeFirstResponder(nil)
                try await Task.sleep(for: .milliseconds(200))
                #expect(field.stringValue == name)
                let preview = try await control("project-edits-preview")
                #expect(preview.isAccessibilityEnabled?() == false)
                view.layoutSubtreeIfNeeded()
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let data = try #require(image.representation(using: .png, properties: [:]))
                try data.write(to: output.appending(path: paired ? "peer-zh.png" : "host-en.png"))
            }
        }
    }
}
#endif
