#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import XCTest
@testable import AidesDesktop

/// A third paired process in scripts/test-component-lifecycle.py. Only the
/// native buttons can submit edits. Two independent windows verify the results.
final class ComponentLifecycleWindowTests: XCTestCase {
    @MainActor func testConfirmation() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let fd = env["AIDES_LIFECYCLE_PIPE"].flatMap(Int32.init),
              let port = env["AIDES_PEER_PORT"].flatMap(Int.init), (1024...65535).contains(port), port != 8317,
              let ca = env["AIDES_PEER_CA"], let folder = env["AIDES_LIFECYCLE_WINDOW"],
              let id = env["AIDES_TEST_AREA"].flatMap(UUID.init(uuidString:)),
              let action = env["AIDES_LIFECYCLE_ACTION"], ["leave", "uninstall"].contains(action) else {
            throw XCTSkip("Run scripts/test-component-lifecycle.py DEBUG_PRODUCTS PNG_DIR")
        }
        let pipe = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let code = try XCTUnwrap(String(data: pipe.read(upToCount: 64) ?? Data(), encoding: .utf8))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        let trust = try PeerTrust(Data(contentsOf: URL(fileURLWithPath: ca)))
        let session = URLSession(configuration: configuration, delegate: trust, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try await ServerClient.$testSession.withValue(session) {
            var server = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:\(port)"))
            server.credential = try await server.post(["pair"], body: ["code": code, "name": "Review Mac"])
            let initial: SyncBootstrap = try await server.get(["sync", "bootstrap"])
            _ = NSApplication.shared
            let workspace = Workspace()
            workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
            let uninstall = action == "uninstall"
            try workspace.activateLoopbackPeer(initial, using: server, local: uninstall)
            let area = try XCTUnwrap(workspace.state.areas.first { $0.id == id && $0.name == "Coding" })
            let client = ComponentClient(workspace: workspace, area: uninstall ? nil : area.id)
            await client.refresh()
            let catalog = try XCTUnwrap(client.catalog)
            let revision = try XCTUnwrap(client.revision)
            let package = try XCTUnwrap(client.installations.first)
            XCTAssertEqual(package["manifest"]?.fieldID, "calendar")
            let localization = DesktopLocalization()
            localization.language = uninstall ? .simplifiedChinese : .english
            try await DesktopLocalization.$shared.withValue(localization) {
                let model = CenterModel(workspace: workspace, client: client, media: CenterMedia(useSeed: false))
                model.start(on: .installed)
                let item = try XCTUnwrap(model.installed.first)
                let identifier = uninstall ? "center-uninstall-" + item.shortID : "context-remove-" + package.fieldID
                let parent = Group {
                    if uninstall {
                        CenterRow(item: item, width: 760, first: true, installedList: true)
                            .environment(model).padding(20)
                    } else {
                        AreaComponentsSection(workspace: workspace, area: area, client: client) { _ in
                            XCTFail("Removing a component must not open its settings")
                        }
                    }
                }
                .frame(width: 800, height: 780)
                .desktopColors()
                .environment(\.locale, L10n.locale)
                .environment(\.colorScheme, uninstall ? .dark : .light)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 780),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: uninstall ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                window.alphaValue = 0
                defer { window.close() }
                window.contentView = NSHostingView(rootView: parent)
                window.orderBack(nil)
                let output = URL(fileURLWithPath: folder).appending(path: action + ".png")
                for cancel in [true, false] {
                    try await self.press(identifier, in: window)
                    try await self.wait("missing confirmation") { window.attachedSheet?.isVisible == true }
                    let sheet = try XCTUnwrap(window.attachedSheet)
                    try await Task.sleep(for: .milliseconds(350))
                    let view = try XCTUnwrap(sheet.contentView)
                    view.layoutSubtreeIfNeeded()
                    let content = self.descendants(view)
                    let text = content.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
                    XCTAssertTrue(text.contains("Coding"))
                    XCTAssertEqual(text.contains("Design"), uninstall)
                    if uninstall {
                        XCTAssertTrue(text.contains("来源  本地导入"))
                        XCTAssertFalse(text.contains("邮件草稿"))
                        XCTAssertFalse(text.contains("第三方授权"))
                        XCTAssertTrue(text.contains("自动化"))
                        XCTAssertTrue(text.contains("保留数据集"))
                    }
                    let buttons = content.compactMap { $0 as? NSButton }.filter { $0.isEnabled }
                    let safe = try XCTUnwrap(buttons.first { $0.title == L10n.text("Cancel") })
                    let title = uninstall ? L10n.text("Uninstall") : AreaComponentRemoval.label
                    let destructive = try XCTUnwrap(buttons.first { $0.title == title })
                    XCTAssertTrue(sheet.defaultButtonCell === safe.cell)
                    if cancel {
                        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                        // A system alert's transparent material normally draws over
                        // the presenting window. Keep the sample entirely offscreen.
                        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: image))
                        NSGraphicsContext.saveGraphicsState()
                        NSGraphicsContext.current = context
                        view.effectiveAppearance.performAsCurrentDrawingAppearance {
                            NSColor.windowBackgroundColor.setFill()
                            view.bounds.fill()
                            view.displayIgnoringOpacity(view.bounds, in: context)
                        }
                        NSGraphicsContext.restoreGraphicsState()
                        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: output)
                    }
                    (cancel ? safe : destructive).performClick(nil)
                    try await self.wait("confirmation remained visible") { window.attachedSheet == nil }
                    if cancel {
                        await client.refresh(force: true)
                        XCTAssertEqual(client.revision, revision)
                        XCTAssertEqual(client.installations, catalog.items("installations"))
                        XCTAssertEqual(client.bindings, catalog.items("bindings"))
                        try pipe.write(contentsOf: Data("cancelled\n".utf8))
                        guard pipe.readData(ofLength: 1) == Data([1]) else { throw ServerError.invalidResponse }
                    } else {
                        try await self.wait("missing readback") {
                            !client.busy && !model.loading && client.revision == revision + 1
                        }
                        XCTAssertNil(model.uninstallIssue)
                        XCTAssertEqual(client.installations.isEmpty, uninstall)
                        XCTAssertTrue(client.members.isEmpty)
                        try pipe.write(contentsOf: Data("confirmed\n".utf8))
                    }
                }
            }
        }
    }

    @MainActor private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    @MainActor private func wait(_ stage: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !ready() {
            guard ContinuousClock.now < deadline else {
                XCTFail(stage)
                throw ServerError.invalidResponse
            }
            try await Task.sleep(for: .milliseconds(60))
        }
    }

    @MainActor private func press(_ id: String, in window: NSWindow) async throws {
        let view = try XCTUnwrap(window.contentView)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        try await wait("missing action " + id) {
            view.layoutSubtreeIfNeeded()
            _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
            _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
            var stack: [AnyObject] = [view]
            var seen = Set<ObjectIdentifier>()
            while let node = stack.popLast(), seen.count < 800 {
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                if node.accessibilityIdentifier?() == id, node.isAccessibilityEnabled?() != false,
                   let frame = node.accessibilityFrame?(), !frame.isEmpty,
                   window.convertToScreen(view.convert(view.bounds, to: nil)).contains(frame),
                   node.accessibilityPerformPress?() == true { return true }
                stack += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return false
        }
    }
}
#endif
