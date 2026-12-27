#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import XCTest
@testable import AidesDesktop

/// scripts/test-activation-windows.py provisions this peer with an isolated
/// HTTPS server, a synthetic second device and the archived Calendar package.
final class ActivationWindowTests: XCTestCase {
    @MainActor func testJoinOrRepair() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let fd = env["AIDES_ACTIVATION_PIPE"].flatMap(Int32.init),
              let port = env["AIDES_PEER_PORT"].flatMap(Int.init), (1024...65535).contains(port), port != 8317,
              let ca = env["AIDES_PEER_CA"], let path = env["AIDES_ACTIVATION_WINDOW"],
              let area = env["AIDES_TEST_AREA"].flatMap(UUID.init(uuidString:)) else {
            throw XCTSkip("Run scripts/test-activation-windows.py with debug products")
        }
        let pipe = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let code = try XCTUnwrap(String(data: pipe.availableData, encoding: .utf8))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let trust = try PeerTrust(Data(contentsOf: URL(fileURLWithPath: ca)))
        let session = URLSession(configuration: configuration, delegate: trust, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try await ServerClient.$testSession.withValue(session) {
            var server = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:\(port)"))
            let body = ["code": code, "name": "Same Mac"]
            server.credential = try await server.post(["pair"], body: body)
            let initial: SyncBootstrap = try await server.get(["sync", "bootstrap"])
            let workspace = Workspace()
            workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
            try workspace.activateLoopbackPeer(initial, using: server, local: env["AIDES_LOCAL"] == "1")
            defer { workspace.stopTestPeer() }
            let client = ComponentClient(workspace: workspace, area: area)
            await client.refresh()
            let item = try XCTUnwrap(client.installations.first)
            let target = try XCTUnwrap(ComponentSetupTarget(item, device: workspace.deviceID, reset: workspace.workspaceResetRevision))
            let language = DesktopLocalization(preferences: .standard)
            let dark = env["AIDES_DARK"] == "1"
            language.language = dark ? .simplifiedChinese : .english
            try await DesktopLocalization.$shared.withValue(language) {
                try await self.exercise(workspace, target, area, client: client, dark: dark, folder: URL(fileURLWithPath: path))
            }
            try pipe.write(contentsOf: Data("opened\n".utf8))
        }
    }

    @MainActor private func exercise(_ workspace: Workspace, _ target: ComponentSetupTarget, _ area: UUID,
                                     client: ComponentClient, dark: Bool, folder: URL) async throws {
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let typography = DesktopTypography(ui: dark ? 18 : 14)
        var destination: WorkspacePage?
        let initialRevision = try XCTUnwrap(client.revision)
        let limited = ProcessInfo.processInfo.environment["AIDES_LIMIT"] == "1"
        let selected = try XCTUnwrap(workspace.state.areas.first { $0.id == area })
        let session = AreaAddSession(workspace: workspace, area: selected, client: client)
        if limited {
            session.reconcile()
            let candidate = try XCTUnwrap(session.candidates.first(where: target.matches))
            session.enqueue(candidate)
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while session.review == nil && session.isProcessing && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(35))
            }
            let review = try XCTUnwrap(session.review)
            XCTAssertEqual(review.item, candidate)
            XCTAssertEqual(client.revision, initialRevision)
            XCTAssertTrue(session.added.isEmpty)
        }
        let root = Group {
            if limited {
                JoinReviewWindow(workspace: workspace, area: selected, session: session)
            } else {
                ComponentSetupFlow(workspace: workspace, target: target, close: {
                    XCTFail("Setup closed unexpectedly")
                }, open: { id, page in
                    XCTAssertEqual(id, area)
                    destination = page
                })
            }
        }
        .frame(width: dark ? 530 : 800, height: 780)
        .background(Color(nsColor: .windowBackgroundColor))
        .desktopColors()
        .font(typography.uiFont(.body))
        .environment(\.desktopTypography, typography)
        .environment(\.locale, L10n.locale)
        .environment(\.colorScheme, dark ? .dark : .light)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }

        @MainActor func capture(_ name: String) throws {
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let bytes = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            try bytes.write(to: folder.appending(path: name + ".png"))
        }

        @MainActor func press(_ identifier: String, stage: String) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            repeat {
                try await Task.sleep(for: .milliseconds(140))
                host.layoutSubtreeIfNeeded()
                _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
                var nodes = [host as AnyObject]
                var seen = Set<ObjectIdentifier>()
                var labels = [String]()
                var matches = [AnyObject]()
                while let node = nodes.popLast(), seen.count < 800 {
                    guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                    if let id = node.accessibilityIdentifier?(), id.hasPrefix(identifier),
                       node.isAccessibilityEnabled?() != false {
                        matches.append(node)
                    }
                    if let label = node.accessibilityLabel?() { labels.append(label) }
                    if let value = (node as? NSAccessibilityProtocol)?.accessibilityValue() as? String { labels.append(value) }
                    nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                }
                for match in matches {
                    try capture(stage)
                    if identifier == "activation-confirm" {
                        let button = try XCTUnwrap(match.accessibilityFrame?())
                        let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
                        XCTAssertFalse(button.isEmpty)
                        XCTAssertTrue(bounds.contains(button), "Confirmation must fit the first screen")
                        XCTAssertFalse(labels.contains { $0.contains("Community · Local ·") ||
                            ($0.contains("Work") && $0.contains(target.id.uuidString.prefix(8))) })
                    }
                    if let toggle = match as? NSSwitch {
                        // PlatformSwitch may return false after delivering the
                        // action. Press once, then verify the grant on both peers.
                        XCTAssertEqual(toggle.state, .on)
                        XCTAssertFalse(toggle.isHiddenOrHasHiddenAncestor)
                        XCTAssertTrue(toggle.isEnabled)
                        _ = toggle.accessibilityPerformPress()
                        return
                    }
                    if match.accessibilityPerformPress?() == true { return }

                }
            } while ContinuousClock.now < deadline
            try capture("failed-" + stage)
            throw ServerError.invalidResponse
        }

        if !limited { try await press("setup-area-" + area.uuidString, stage: "area") }
        try await Task.sleep(for: .milliseconds(500))
        if limited {
            // A feature must be accessible immediately without opening
            // advanced permissions or the source editor first.
            try await press("activation-connector:calendar-schedule", stage: "visible-features")
            try await Task.sleep(for: .milliseconds(350))
        }
        try await press("activation-confirm", stage: "preview")
        try await Task.sleep(for: .milliseconds(550))
        if limited {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while session.review != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertNil(session.review)
            XCTAssertFalse(session.isProcessing)
            XCTAssertEqual(client.revision, initialRevision + 1)
            let member = try XCTUnwrap(client.members.first(where: target.matches))
            XCTAssertEqual(session.added, [AreaAddSession.Key(member)])
            XCTAssertEqual(session.candidates, [member])
            XCTAssertFalse(AreaComponentActivation.hasPending(workspace: workspace, client: client, item: member))
            session.enqueue(member)
            XCTAssertFalse(session.isProcessing)
            try capture("added")
        } else {
            try await press("activation-open-", stage: "saved")
        }
        let check = ComponentClient(workspace: workspace, area: area)
        await check.refresh()
        let view = try XCTUnwrap(check.pages("view").first)
        if limited { XCTAssertNil(destination) }
        else { XCTAssertEqual(destination, .component(view.fieldID)) }
        XCTAssertEqual(check.revision, initialRevision + 1)
        XCTAssertEqual(check.bindings.count, 4)
        XCTAssertEqual(check.datasets.count, 1)
        let package = try XCTUnwrap(check.installations.first)
        let entry = try XCTUnwrap(package["manifest"]?.items("connectors").first)
        let revision = try XCTUnwrap(check.revision)
        let extra = try XCTUnwrap(ComponentBindingSession(client: check, revision: revision, item: package,
                                                         entry: entry, kind: "connector", existing: nil))
        XCTAssertEqual(Set(extra.draft.value.strings("operations")), ["list", "commit", "agenda", "schedule"])
        XCTAssertNil(extra.draft.value["slots"])
        let connector = try XCTUnwrap(check.bindings.first { $0.text("kind") == "connector" })
        let saved = try XCTUnwrap(ComponentBindingSession(client: check, revision: revision, item: package,
                                                         entry: entry, kind: "connector", existing: connector))
        XCTAssertEqual(saved.draft.value["operations"], connector["operations"])
    }
}

/// The test window hosts just the top layer to exercise its real native
/// confirmation control. Returning to the selector keeps the same session.
private struct JoinReviewWindow: View {
    let workspace: Workspace
    let area: Area
    let session: AreaAddSession

    var body: some View {
        if let request = session.review {
            AreaJoinReview(workspace: workspace, area: area, client: session.client, item: request.item) {
                session.endReview(request, confirmed: true)
                session.reviewDismissed()
            } close: {
                XCTFail("Join review closed without confirmation")
            }
        } else {
            AreaAddSheet(workspace: workspace, area: area, session: session)
        }
    }
}
#endif
