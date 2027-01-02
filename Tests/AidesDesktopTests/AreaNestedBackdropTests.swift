#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Keep the actual parent and child clients, including session leases and
/// onDismiss refreshes. The entire ephemeral URLSession terminates here.
private final class NestedAreaTransport: URLProtocol, @unchecked Sendable {
    @MainActor static var host: ManagementHost?
    @MainActor static var requests = [String]()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private struct Delivery: Sendable {
        let transport: NestedAreaTransport
        @MainActor func run() async { await transport.deliver() }
    }

    override func startLoading() {
        let delivery = Delivery(transport: self)
        Task { @MainActor in await delivery.run() }
    }

    @MainActor private func deliver() async {
        do {
            guard let host = Self.host, let url = request.url,
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer " + host.device.uuidString,
                  request.httpMethod == "POST", url.path == "/api/v1/components/manage",
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            else {
                Self.requests.append(request.url?.path ?? "missing route")
                throw ServerError.invalidResponse
            }
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count > 0 else { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let fields = try JSONDecoder().decode(ComponentClient.Payload.self, from: data)
            let action = fields["action"]?.stringValue ?? "unknown"
            Self.requests.append(action)
            let value: ComponentJSON
            let item = host.packages[0]
            let binding = ComponentJSON.object(["id": .string(host.area.id.uuidString), "kind": .string("skill"),
                "entry": .string("compare"), "enabled": .bool(true), "configuredEnabled": .bool(true),
                "area": .string(host.area.id.uuidString), "installation": .string(item.fieldID), "version": .number(1)])
            if action == "componentPending", fields["area"] == .string(host.area.id.uuidString),
               fields["workspaceID"] == .string(host.workspace.uuidString), fields["project"] == nil {
                value = .object(["items": .array([])])
            } else if action == "activationPreview", fields["installation"] == item["id"] {
                let on = fields["intent"]?["enabled"]?["skill:compare"]?.boolValue ?? true
                let row = binding.updating("binding", binding["id"]).updating("unchanged", .bool(on))
                    .updating("status", .string(on ? "ready" : "disabled"))
                    .updating("shouldDisable", .bool(!on)).updating("canResume", .bool(true))
                    .updating("reason", on ? nil : .string("disabled"))
                value = ComponentJSON.object(fields).updating("featureSwitchVersion", .number(1))
                    .updating("digest", item["digest"]).updating("entries", .array([row]))
            } else {
                let reply = try await host.makeClient().request(action, fields)
                value = action == "catalog" ? reply.updating("bindings", .array([binding])) : reply
            }
            let bytes = try JSONEncoder().encode(value)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
struct AreaNestedBackdropTests {
    private final class Route: ObservableObject {
        @Published var open = false
        var closes = 0
        var underlyingClicks = 0
    }

    private struct Root: View {
        @ObservedObject var route: Route
        let workspace: Workspace
        let area: UUID

        var body: some View {
            Color.clear.frame(width: 1300, height: 930)
                .contentShape(.rect)
                .onTapGesture { route.underlyingClicks += 1 }
                .sheet(isPresented: $route.open, onDismiss: { route.closes += 1 }) {
                    ContextSettingsSheet(workspace: workspace, area: area, initialComponents: true)
                }
        }
    }

    private func wait(_ message: String, until ready: () -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while !ready() {
            guard ContinuousClock.now < limit else {
                Issue.record("Timed out waiting for \(message)")
                throw ServerError.invalidResponse
            }
            try await Task.sleep(for: .milliseconds(80))
        }
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(500))
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    private func control(_ id: String, in window: NSWindow) -> AnyObject? {
        guard let view = window.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 24, y: 24)))
        var queue = descendants(view).map { $0 as AnyObject }
        var seen = Set<ObjectIdentifier>()
        while let node = queue.popLast(), seen.count < 1200 {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            if node.accessibilityIdentifier?() == id, node.isAccessibilityEnabled?() != false { return node }
            queue += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return nil
    }

    private func press(_ id: String, in window: NSWindow) async throws {
        try await wait(id) { control(id, in: window) != nil }
        let button = try #require(control(id, in: window))
        try #require(button.accessibilityPerformPress?() == true)
        try await settle()
    }

    private func choose(_ title: String, in alert: NSWindow) async throws {
        let view = try #require(alert.contentView)
        let button = try #require(descendants(view).compactMap { $0 as? NSButton }.first { $0.title == title })
        button.performClick(nil)
        try await settle()
    }

    private func click(_ window: NSWindow, at point: NSPoint = NSPoint(x: 6, y: 6)) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            NSApp.sendEvent(event)
        }
        try await settle()
    }

    // Use points on the exposed parent content, never an arbitrary screen
    // coordinate. A native sheet can be flush with the top edge of its parent.
    private enum Edge: CaseIterable { case left, right, top, bottom }

    private func clickEdge(_ edge: Edge, of root: NSWindow, behind sheet: NSWindow) async throws {
        let rect = root.contentLayoutRect.insetBy(dx: 6, dy: 6)
        let point: NSPoint
        switch edge {
        case .left: point = .init(x: rect.minX, y: rect.midY)
        case .right: point = .init(x: rect.maxX, y: rect.midY)
        case .top: point = .init(x: rect.minX + 12, y: rect.maxY)
        case .bottom: point = .init(x: rect.midX, y: rect.minY)
        }
        try #require(!sheet.frame.contains(root.convertPoint(toScreen: point)))
        print("NestedArea", root.windowNumber, edge, point, "→", sheet.windowNumber)
        try await click(root, at: point)
    }

    private func capture(_ stage: String, _ sheet: NSWindow) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_TEST_NESTED_AREA_EVIDENCE"] else { return }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let view = try #require(sheet.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        let context = try #require(NSGraphicsContext(bitmapImageRep: image))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill()
            view.displayIgnoringOpacity(view.bounds, in: context)
        }
        NSGraphicsContext.restoreGraphicsState()
        let bytes = try #require(image.representation(using: .png, properties: [:]))
        try bytes.write(to: folder.appending(path: stage + ".png"), options: .atomic)
        print("NestedArea \(stage): \(sheet.sheetParent?.windowNumber ?? -1) → \(sheet.windowNumber)")
    }

    @Test func memberSettingsThenAddThenRemoveAndUnsavedArea() async throws {
        _ = NSApplication.shared
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let dark = ProcessInfo.processInfo.environment["AIDES_DARK"] == "1"
        let reset = ComponentManagementTests().useWindowLanguage(dark ? .simplifiedChinese : .english)
        defer { reset() }
        let host = ManagementHost()
        host.activation = true
        let first = host.packages[0].fieldID
        host.joined = [first]
        let skill = ComponentJSON.object(["id": .string("compare"), "name": .string(ccText("Compare excerpts", "对比摘录"))])
        host.packages[0] = host.packages[0].updating("manifest", host.packages[0]["manifest"]?.updating("skills", .array([skill])))
        NestedAreaTransport.host = host
        NestedAreaTransport.requests = []
        defer {
            print("NestedArea requests", NestedAreaTransport.requests)
            NestedAreaTransport.host = nil
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NestedAreaTransport.self]
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let peer = try ServerClient.$testSession.withValue(session) {
            ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53726"),
                         credential: .init(token: host.device.uuidString, deviceID: host.device),
                         requests: ConnectionRequests(revoked: {}))
        }
        let workspace = Workspace(preview: true)
        workspace.state = AppState()
        workspace.state.areas = [host.area]
        workspace.previewConnection(.init(mode: .local, workspaceID: host.workspace))
        workspace.previewPeer(peer, cursor: .init(workspaceID: host.workspace, generation: UUID(), position: 0))
        let route = Route()
        let window = NSWindow(contentRect: NSRect(x: 8, y: 8, width: 1300, height: 930),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = Root(route: route, workspace: workspace, area: host.area.id)
            .environment(\.locale, L10n.locale)
            .environment(\.colorScheme, dark ? .dark : .light)
        window.contentView = NSHostingView(rootView: root)
        window.orderBack(nil)
        defer { window.close() }
        try await settle()
        route.open = true
        try await settle()
        let parent = try #require(window.attachedSheet)
        let gear = "area-manage-" + first
        try await wait("members") { control(gear, in: parent) != nil }
        try capture("members", parent)
        for edge in Edge.allCases {
            try await press(gear, in: parent)
            let detail = try #require(parent.attachedSheet)
            if edge == .left {
                try capture("feature-settings", detail)
                try await click(detail)
                #expect(parent.attachedSheet === detail)
            }
            try await clickEdge(edge, of: window, behind: detail)
            try #require(window.attachedSheet === parent && parent.attachedSheet == nil)
            #expect(route.open && route.closes == 0 && host.writes.isEmpty)
        }

        try await press(gear, in: parent)
        let editing = try #require(parent.attachedSheet)
        let view = try #require(editing.contentView)
        func activeSwitch() -> NSSwitch? {
            descendants(view).compactMap { $0 as? NSSwitch }.first { $0.isEnabled }
        }
        try await wait("editable skill") { activeSwitch()?.state == .on }
        let toggle = try #require(activeSwitch())
        _ = toggle.accessibilityPerformPress()
        try await wait("unsaved skill") { activeSwitch()?.state == .off }
        try capture("feature-draft", editing)
        for keep in [true, false] {
            try await click(window)
            let discard = try #require(editing.attachedSheet)
            try await click(parent)
            try await click(editing)
            try #require(window.attachedSheet === parent && parent.attachedSheet === editing && editing.attachedSheet === discard)
            try capture(keep ? "feature-keep" : "feature-discard", discard)
            try await choose(L10n.text(keep ? "Keep editing" : "Discard changes"), in: discard)
            if keep {
                #expect(parent.attachedSheet === editing && editing.attachedSheet == nil)
                #expect(activeSwitch()?.state == .off)
            }
        }
        try #require(parent.attachedSheet == nil && window.attachedSheet === parent)
        #expect(host.writes.isEmpty)
        try await press("area-add-components", in: parent)
        let add = try #require(parent.attachedSheet)
        try capture("add", add)
        let additions = host.packages[1...2].map(\.fieldID)
        for id in additions {
            try await press("add-" + id, in: add)
            try await wait("activation") { host.joined.contains(id) && control("add-" + id, in: add) == nil }
            #expect(parent.attachedSheet === add && window.attachedSheet === parent)
        }
        try capture("added", add)
        try await click(parent)
        try #require(window.attachedSheet === parent && parent.attachedSheet == nil)
        for id in additions { #expect(control("area-manage-" + id, in: parent) != nil) }
        try capture("returned", parent)

        for edge in Edge.allCases {
            try await press("area-add-components", in: parent)
            let reopened = try #require(parent.attachedSheet)
            try await clickEdge(edge, of: window, behind: reopened)
            try #require(window.attachedSheet === parent && parent.attachedSheet == nil)
        }
        try await press("context-remove-" + first, in: parent)
        let confirmation = try #require(parent.attachedSheet)
        try await click(window)
        try await click(parent)
        try #require(parent.attachedSheet === confirmation && window.attachedSheet === parent)
        try capture("remove", confirmation)
        try await choose(L10n.text("Cancel"), in: confirmation)
        try #require(parent.attachedSheet == nil && control(gear, in: parent) != nil)
        #expect(route.open && route.closes == 0 && route.underlyingClicks == 0)
        #expect(host.joined == Set([first] + additions))

        try await press("context-settings-gearshape", in: parent)
        try await press("area-tint-red", in: parent)
        try capture("dirty", parent)
        for keep in [true, false] {
            try await click(window)
            let discard = try #require(parent.attachedSheet)
            try await click(window)
            try #require(window.attachedSheet === parent && parent.attachedSheet === discard)
            try capture(keep ? "keep-alert" : "discard-alert", discard)
            try await choose(L10n.text(keep ? "Keep editing" : "Discard changes"), in: discard)
            if keep {
                #expect(parent.attachedSheet == nil && window.attachedSheet === parent)
                try capture("kept", parent)
            }
        }
        #expect(!route.open && window.attachedSheet == nil && route.closes == 1 && route.underlyingClicks == 0)
        for (index, edge) in Edge.allCases.enumerated() {
            route.open = true
            try await settle()
            let reopened = try #require(window.attachedSheet)
            try await wait("members after reopening") { control(gear, in: reopened) != nil }
            try await clickEdge(edge, of: window, behind: reopened)
            try #require(!route.open && window.attachedSheet == nil)
            #expect(route.closes == index + 2 && route.underlyingClicks == 0)
        }
        #expect(workspace.state.areas.map(AreaSettingsView.Fields.init) == [AreaSettingsView.Fields(host.area)])
        #expect(host.writes.compactMap { $0["installation"]?.stringValue } == additions)
        #expect(host.writes.allSatisfy { $0["action"]?.stringValue == "activate" })
        #expect(NestedAreaTransport.requests.filter { !["revision", "catalog", "index", "componentPending", "activationPreview"].contains($0) }
                == ["activate", "activate"])
    }
}
#endif
