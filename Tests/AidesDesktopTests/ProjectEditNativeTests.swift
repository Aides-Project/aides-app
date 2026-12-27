#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ProjectEditNativeTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_EDIT_PREVIEWS"] != nil))
    func selectOneFileThenConfirm() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_EDIT_PREVIEWS"]))
        let items = ["overview.md", "summary.md", "readme.md"].map { name in
            ProjectEditItem(id: UUID(), kind: .modify, name: name, destination: nil, before: "Pending\n",
                            after: "Ready\n", beforeDigest: nil, afterDigest: nil, beforeBytes: 8, afterBytes: 6,
                            status: .pending)
        }
        let studio = PairedDevice(name: "Studio"), laptop = PairedDevice(name: "Laptop")
        let workspace = Workspace(preview: true)
        let project = Project(name: "Planning", areaID: UUID())
        workspace.state.projects = [project]
        workspace.state.devices = [studio, laptop]
        workspace.deviceID = laptop.id
        workspace.files.board.host = studio.id
        workspace.previewConnection(.init(mode: .remote("https://fixture.example.invalid")))
        let plan = ProjectEditPlan(id: UUID(), run: UUID(), project: project.id, device: studio.id, undoOf: nil,
                                   expires: .now.addingTimeInterval(300), recoveryExpires: .now.addingTimeInterval(86400),
                                   sequence: 1, fingerprint: String(repeating: "a", count: 64), items: items)
        let suite = "test.project.review." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: prefs)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let key = UserDefaults.argumentDomain
        let original = UserDefaults.standard.volatileDomain(forName: key)
        try await DesktopLocalization.$shared.withValue(language) {
            for dark in [false, true] {
                // The argument domain also overrides named suites. Scope it to this window.
                let target: AppLanguage = dark ? .simplifiedChinese : .english
                let args = original.merging(["aides.language": target.rawValue]) { _, new in new }
                UserDefaults.standard.setVolatileDomain(args, forName: key)
                defer { UserDefaults.standard.setVolatileDomain(original, forName: key) }
                language.language = target
                #expect(language.language == target)
                #expect(ProjectEditKind.modify.reviewTitle == (dark ? "替换文件内容" : "Replace contents"))
                var decisions = [ProjectEditDecision]()
                let context = ProjectEditContext(scope: workspace.state.projects.first { $0.id == plan.project }?.name,
                                                 host: workspace.workspaceHostLabel, warning: nil, chains: [])
                let root = ChatProjectEditReview(plan: plan, device: workspace.deviceLabel(plan.device), undoable: false,
                    decide: { decisions.append($0) }, reverse: { Issue.record("Unexpected undo") }, context: context)
                    .padding(18).frame(width: dark ? 460 : 750, height: 600)
                    .desktopUIFont(.body).background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.desktopTypography, DesktopTypography(ui: dark ? 18 : 14))
                    .environment(\.colorScheme, dark ? .dark : .light)
                let host = NSHostingView(rootView: root)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                defer { window.close() }
                window.orderBack(nil)
                @MainActor func press(_ window: NSWindow, _ identifier: String) async throws {
                    let view = try #require(window.contentView)
                    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
                    repeat {
                        try await Task.sleep(for: .milliseconds(80))
                        view.layoutSubtreeIfNeeded()
                        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                        _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
                        var pending: [AnyObject] = [view]
                        var seen = Set<ObjectIdentifier>()
                        while let item = pending.popLast(), seen.count < 500 {
                            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                            if item.accessibilityIdentifier?() == identifier, item.accessibilityPerformPress?() == true {
                                return
                            }
                            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                        }
                    } while ContinuousClock.now < deadline
                    Issue.record("Missing control \(identifier)")
                    throw ServerError.invalidResponse
                }
                @MainActor func capture(_ view: NSView, name: String) throws {
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let bytes = try #require(image.representation(using: .png, properties: [:]))
                    try bytes.write(to: folder.appending(path: name + (dark ? "-dark.png" : "-light.png")))
                }
                try await press(window, "project-edits-diff-" + items[0].id.uuidString)
                try await Task.sleep(for: .milliseconds(400))
                let detail = try #require(window.attachedSheet)
                #expect(detail.contentLayoutRect.width <= window.contentLayoutRect.width)
                #expect(detail.contentLayoutRect.height <= window.contentLayoutRect.height)
                try capture(try #require(detail.contentView), name: "detail")
                try await press(detail, "project-edits-close-diff")
                try await Task.sleep(for: .milliseconds(400))
                #expect(decisions.isEmpty)
                try await press(window, "project-edits-select-" + items[0].id.uuidString)
                try await Task.sleep(for: .milliseconds(180))
                try capture(host, name: "review")
                try await press(window, "project-edits-review-selection")
                try await Task.sleep(for: .milliseconds(400))
                #expect(decisions.isEmpty)
                let confirming = try #require(window.attachedSheet)
                #expect(confirming.contentLayoutRect.width <= window.contentLayoutRect.width)
                #expect(confirming.contentLayoutRect.height <= window.contentLayoutRect.height)
                try capture(try #require(confirming.contentView), name: "confirm")
                try await press(try #require(window.attachedSheet), "project-edits-confirm")
                try await Task.sleep(for: .milliseconds(300))
                #expect(decisions.map(\.selected) == [[items[0].id]])
            }
        }
    }
}
#endif
