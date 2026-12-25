import AppKit
import ApplicationServices
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct CenterShellTests {
    @Test func compactBreakpointsAndDynamicWidths() {
        func layout(_ width: CGFloat, font: CGFloat = 13) -> CenterLayout {
            CenterLayout(size: CGSize(width: width, height: 780), font: font)
        }
        #expect(layout(1160).sidebar == 226 && layout(1160).bodyWidth == 858)
        #expect(layout(550).compact && layout(550).bodyWidth == 518)
        #expect(layout(570).compact && !layout(571).compact)
        #expect(layout(650, font: 20).compact)
        for width in [320, 550, 571, 704, 705, 830, 980, 1160] {
            let frame = layout(CGFloat(width))
            #expect(frame.bodyWidth + 2 * frame.inset + frame.sidebar == CGFloat(width))
        }
    }
}

#if DEBUG
extension CenterEvidenceTests {
    /// Only inspect this test process and its transparent synthetic window.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_COMPONENT_EVIDENCE"] != nil &&
                       ProcessInfo.processInfo.environment["AIDES_CENTER_FEED"] != nil &&
                       ProcessInfo.processInfo.environment["AIDES_CENTER_REGISTRY"] != nil))
    func nativeCenterButtons() async throws {
        let env = ProcessInfo.processInfo.environment
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        for width: CGFloat in [1160, 550] {
            let fixture = try CenterEvidenceHost(
                snapshot: URL(fileURLWithPath: try #require(env["AIDES_CENTER_REGISTRY"])),
                feed: URL(fileURLWithPath: try #require(env["AIDES_CENTER_FEED"])))
            let client = fixture.client()
            let model = CenterModel(workspace: fixture.workspace, client: client)
            await model.load()
            let size = CGSize(width: width, height: width == 550 ? 720 : 780)
            let root = WorkspaceComponents(workspace: fixture.workspace, review: .constant(nil),
                                           client: client, model: model)
                .frame(width: size.width, height: size.height)
            let view = NSHostingView(rootView: root)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.contentView = view
            defer { window.close() }
            window.orderBack(nil)
            @MainActor func waitForLayout() async throws {
                try await Task.sleep(for: .milliseconds(180))
                view.layoutSubtreeIfNeeded()
            }
            @MainActor func press(_ id: String) async throws {
                try #require(AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success)
                _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
                var seen = Set<ObjectIdentifier>()
                var queue: [AnyObject] = [view]
                var buttons: [String: [AnyObject]] = [:]
                while let item = queue.popLast(), seen.count < 1500 {
                    guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                    if let key = item.accessibilityIdentifier?(), item.accessibilityRole?() == .button {
                        buttons[key, default: []].append(item)
                    }
                    queue += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                }
                try #require(buttons[id]?.count == 1, "Missing or ambiguous \(id) in \(buttons.keys.sorted())")
                let button = try #require(buttons[id]?.first)
                try #require(button.accessibilityPerformPress?() == true)
                try await waitForLayout()
            }
            try await waitForLayout()
            try await press("center-feature")
            #expect(model.current?.shortID == "weather")
            try await press("component-detail-tab-permissions")
            #expect(model.tab == .permissions)
            try await press("component-detail-tab-history")
            #expect(model.tab == .history)
            try await press("component-center-arrow.left")
            #expect(model.page == .discover && model.current == nil)
            try await press("component-center-arrow.right")
            #expect(model.current?.shortID == "weather" && model.tab == .history)
            try await press("component-center-info.circle")
            #expect(model.page == .sources)
            if width == 550 {
                try await press("component-center-sidebar.left")
                let frame = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: frame)
                let data = try #require(frame.representation(using: .png, properties: [:]))
                let directory = URL(fileURLWithPath: try #require(env["AIDES_COMPONENT_EVIDENCE"]))
                try data.write(to: directory.appending(path: "overlay.png"), options: .atomic)
            }
            try await press("center-nav-installed")
            #expect(model.page == .installed)
            if width == 1160 {
                try await press("center-nav-updates")
                #expect(model.page == .updates)
                try await press("component-center-host")
                #expect(model.page == .sources)
                try await press("center-nav-all")
                #expect(model.page == .all)
            }
        }
    }
}
#endif
