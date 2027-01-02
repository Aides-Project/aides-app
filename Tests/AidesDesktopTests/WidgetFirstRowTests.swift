#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Exercise the real Dashboard, header, native button, scroll view and queue.
@MainActor
struct WidgetFirstRowTests {
    private final class TallWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private typealias JSON = ComponentJSON
    @MainActor private final class Host {
        let area = Area(name: "Synthetic", icon: .book, sortOrder: 0)
        let package = UUID().uuidString, generation = UUID().uuidString
        let workspace = UUID().uuidString, source = UUID().uuidString
        var row = 1
        var column = 4
        var writes = 0
        var id: String { source + ":large" }
        func respond(_ fields: ComponentClient.Payload) throws -> JSON {
            let scope = area.id.uuidString
            if fields["action"] == .string("widgetLayout") {
                let items = try #require(fields["items"]?.arrayValue)
                try #require(items.count == 1 && items[0].fieldID == id)
                column = try #require(items[0]["column"]?.intValue)
                try #require(fields["layoutVersion"] == .number(3))
                row = try #require(items[0]["row"]?.intValue)
                writes += 1
                return .object(["requestID": fields["requestID"] ?? .null, "area": .string(scope),
                                "areaRevision": .number(Double(writes)), "widgetRevision": .number(Double(writes))])
            }
            try #require(fields["action"] == .string("catalog"))
            let binding = JSON.object(["id": .string(source), "kind": .string("widget"), "version": .number(1),
                "installation": .string(package), "area": .string(scope), "name": .string("Agenda"),
                "enabled": .bool(true), "configuredEnabled": .bool(true)])
            let entry = JSON.object(["id": .string(id), "binding": .string(source), "generation": .string(generation),
                "version": .number(1), "size": .string("large"), "name": .string(""), "placeholder": .bool(true),
                "hidden": .bool(false), "row": .number(Double(row)), "column": .number(Double(column))])
            return .object(["workspaceID": .string(workspace), "revision": .number(1), "memberships": .bool(true),
                "areaEnabled": .bool(true), "componentsAlwaysOn": .number(1), "widgetRevision": .number(Double(writes)),
                "bindings": .array([binding]), "installations": .array([.object(["id": .string(package),
                    "generation": .string(generation), "memberAreas": .array([.string(scope)])])]),
                "widgetGrid": .object(["version": .number(3), "columns": .number(10),
                    "areaRevision": .number(Double(writes)), "items": .array([entry])])])
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_DRAG"] == "1"))
    func wholeCardThroughUpperEdgeAndBack() async throws {
        _ = NSApplication.shared
        var ax: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &ax) != .success {
            NSApp.finishLaunching()
        }
        for rtl in [false, true] {
            for grip in [14, 204, 388] {
                let host = Host()
                try await inspect(host, rtl: rtl, grip: grip)
                try await inspect(host, rtl: rtl, grip: grip, reopening: true)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_DRAG"] == "1"))
    func cornersCenterAndLowerEdge() async throws {
        _ = NSApplication.shared
        var ax: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &ax) != .success {
            NSApp.finishLaunching()
        }
        for rtl in [false, true] {
            let host = Host()
            let targets = [(0, 0), (0, 8), (4, 8), (4, 0), (2, 4), (4, 4), (0, 4)]
            try await inspect(host, rtl: rtl, grip: 204, edges: targets)
            try await inspect(host, rtl: rtl, grip: 204, reopening: true, edges: targets)
        }
    }

    private func inspect(_ host: Host, rtl: Bool, grip: Int, reopening: Bool = false,
                         edges: [(Int, Int)] = []) async throws {
        let workspace = Workspace(preview: true)
        workspace.deviceID = UUID()
        workspace.state.areas = [host.area]
        let client = ComponentClient(area: host.area.id) { try host.respond($0) }
        await client.refresh(force: true)
        let session = try #require(AreaSession(preview: workspace, client: client))
        let dashboard = AreaDashboard(workspace: workspace, area: host.area, session: session, selection: .dashboard,
                                 show: { _ in Issue.record("Opened panel") },
                                 openSettings: { Issue.record("Opened settings") })
            .environment(\.appearsActive, true)
            .environment(\.layoutDirection, rtl ? .rightToLeft : .leftToRight)
            .desktopColors()
            .background(Color(nsColor: .windowBackgroundColor))
        // Match a full-height workspace with the navigation pane alongside.
        let root = HStack(spacing: 0) {
            Color.clear.frame(width: 428)
            dashboard.frame(maxWidth: .infinity, maxHeight: .infinity)
                .scrollContentBackground(.hidden)
        }.frame(width: 2560)
        let window = TallWindow(contentRect: .init(x: 0, y: 0, width: 2560, height: 1440),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let view = NSHostingView(rootView: root)
        window.contentView = view
        window.setContentSize(.init(width: 2560, height: 1440))
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        if !edges.isEmpty && !reopening {
            window.setContentSize(.init(width: 2560, height: 650))
            try await Task.sleep(for: .milliseconds(200))
            window.setContentSize(.init(width: 2560, height: 1440))
        }
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
            session.invalidate()
        }
        try await Task.sleep(for: .milliseconds(280))
        view.layoutSubtreeIfNeeded()
        let layout = client.widgetLayout
        try #require(layout.grid?.columns == 10 && DashboardGridCards(client).canMove(host.id))
        let geometry = WidgetGridGeometry(width: 2084, scale: window.backingScaleFactor)
        func element(_ id: String) -> CGRect? {
            var windows: CFTypeRef?
            view.layoutSubtreeIfNeeded()
            _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
            _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 24, y: 24)))
            var nodes = [view as AnyObject], seen = Set<ObjectIdentifier>()
            while let node = nodes.popLast(), seen.count < 1024 {
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                if node.accessibilityIdentifier?() == id, let frame = node.accessibilityFrame?() {
                    return view.convert(window.convertFromScreen(frame), from: nil)
                }
                nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return nil
        }
        func scroll(_ node: NSView) -> NSScrollView? {
            if let s = node as? NSScrollView { return s }
            for child in node.subviews { if let s = scroll(child) { return s } }
            return nil
        }
        let clip = try #require(scroll(view)?.contentView)
        let viewport = view.convert(clip.bounds, from: clip)
        for _ in 0..<12 where element("edit-dashboard") == nil {
            try await Task.sleep(for: .milliseconds(80))
        }
        let edit = try #require(element("edit-dashboard"))
        let title = try #require(element("workspace-page-title"))
        let top = viewport.minY
        // SwiftUI can expose the scroll document as the button's AX frame.
        // Measure the actual painted face against the adjacent empty column.
        #expect(viewport.width == 2084 && viewport.height >= 1356)
        func middle(_ column: Int) -> CGFloat {
            let physicalColumn = rtl ? 8 - column : column
            return viewport.minX + CGFloat(physicalColumn) * geometry.pitch + 202
        }
        func paintedCard() throws -> CGRect {
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let scale = CGFloat(image.pixelsWide) / view.bounds.width
            let sample = middle(host.column)
            let background = sample < viewport.midX ? viewport.maxX - 16 : viewport.minX + 16
            func ink(_ x: CGFloat, _ y: CGFloat) -> Bool {
                let py = Int(y * scale)
                let point = image.colorAt(x: Int(x * scale), y: py)?.usingColorSpace(.deviceRGB)
                let bg = image.colorAt(x: Int(background * scale), y: py)?.usingColorSpace(.deviceRGB)
                guard let point, let bg else { return false }
                return abs(point.redComponent - bg.redComponent) + abs(point.blueComponent - bg.blueComponent)
                    + abs(point.greenComponent - bg.greenComponent) > 0.025
            }
            let ys = (Int(top)..<Int(viewport.maxY)).filter { ink(sample, CGFloat($0)) }
            let first = try #require(ys.first)
            let last = try #require(ys.last)
            let xs = (Int(viewport.minX)..<Int(viewport.maxX)).filter { ink(CGFloat($0), CGFloat(first + last) / 2) }
            let left = try #require(xs.first)
            let right = try #require(xs.last)
            return CGRect(x: left, y: first, width: right - left + 1, height: last - first + 1)
        }
        let card = try paintedCard()
        print("GEOMETRY", rtl, grip, reopening, "header", title, "viewport", viewport,
              "offset", clip.bounds.origin, "card", card)
        #expect(abs(title.midY - 25) <= 1 && abs(edit.midY - title.midY) <= 1)
        #expect(abs(top - (50 + 14)) <= 1)
        #expect(abs(card.minY - top - CGFloat(host.row) * geometry.pitch) <= 2)
        #expect(abs(card.width - geometry.size(for: .large).width) <= 2)
        #expect(abs(card.height - geometry.size(for: .large).height) <= 2)
        func capture(_ name: String) throws {
            guard grip == 204, let path = ProcessInfo.processInfo.environment["AIDES_GRID_SHOTS"] else { return }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            try image.representation(using: .png, properties: [:])?.write(
                to: url.appending(path: (rtl ? "rtl-" : "ltr-") + name + ".png"))
        }
        if reopening {
            #expect(host.writes == max(1, edges.count) && host.row == 0 && host.column == 4)
            try capture(edges.isEmpty ? "reopened" : "edges-reopened")
            return
        }
        let x = grip == 14 ? (rtl ? card.maxX - 20 : card.minX + 20) : card.midX
        func send(_ type: NSEvent.EventType, _ y: CGFloat, at horizontal: CGFloat? = nil) async throws {
            let point = view.convert(.init(x: horizontal ?? x, y: y), to: nil)
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(60))
        }
        if !edges.isEmpty {
            for (index, target) in edges.enumerated() {
                let face = try paintedCard()
                let (row, column) = target
                let next = CGPoint(x: middle(column), y: top + CGFloat(row) * geometry.pitch + 202)
                try await send(.leftMouseDown, face.midY, at: face.midX)
                try await send(.leftMouseDragged, next.y, at: next.x)
                try await Task.sleep(for: .milliseconds(200))
                #expect(host.writes == index)
                let key = "r\(row)-c\(column)"
                try capture(key + "-preview")
                try await send(.leftMouseUp, next.y, at: next.x)
                try await Task.sleep(for: .milliseconds(300))
                print("EDGE", rtl, key, "wrote", host.row, host.column)
                try #require(host.writes == index + 1 && !layout.busy)
                #expect(host.row == row && host.column == column)
                let placed = try paintedCard()
                print("PAINT", placed)
                #expect(abs(placed.midX - next.x) <= 2 && abs(placed.midY - next.y) <= 2)
                try capture(key + "-placed")
            }
            return
        }
        try capture("before")
        try await send(.leftMouseDown, card.minY + CGFloat(grip))
        try await send(.leftMouseDragged, top - 6)
        try await send(.leftMouseDragged, top + CGFloat(grip))
        try await Task.sleep(for: .milliseconds(200))
        #expect(host.writes == 0)
        let preview = try paintedCard()
        print("PREVIEW", rtl, grip, preview)
        #expect(abs(preview.minY - top) <= 2)
        try capture("preview")
        try await send(.leftMouseUp, top + CGFloat(grip))
        try await Task.sleep(for: .milliseconds(300))
        #expect(window.attachedSheet == nil)
        #expect(host.writes == 1 && host.row == 0 && !layout.busy)
        let final = try paintedCard()
        #expect(abs(final.minY - top) <= 2)
        try capture("released")
    }
}
#endif
