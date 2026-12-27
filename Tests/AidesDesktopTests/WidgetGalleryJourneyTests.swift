#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Real Dashboard, gallery, source picker, activation form and write queues.
/// Only the ComponentClient transport is synthetic. No paired device is used.
@MainActor
struct WidgetGalleryJourneyTests {
    typealias JSON = ComponentJSON

    @MainActor private final class Host {
        let workspace = Workspace(preview: true)
        let target = Area(name: "Coding", icon: .book, sortOrder: 0)
        let other = Area(name: "Travel", icon: .book, sortOrder: 1)
        let workspaceID = UUID().uuidString
        let calendar = UUID().uuidString, weather = UUID().uuidString, notes = UUID().uuidString
        let generation = UUID().uuidString, weatherGeneration = UUID().uuidString, notesGeneration = UUID().uuidString
        let foreign = UUID().uuidString
        let grants = (0..<6).map { _ in UUID().uuidString }
        let entries = ["Agenda", "Week", "Month", "Schedule", "Schedule", "Forecast"]
        var joined = false
        var loseReceipt = false
        var layoutIssue: WidgetLayoutQueue.ReadOnlyReason?
        var cards = [JSON]()
        var requests = [JSON]()
        var columns = 4
        var widgetRevision = 0
        var revision: Int { joined ? 2 : 1 }
        var writes: [JSON] { requests.filter { $0.text("action") == "widgetLayout" } }

        init() {
            workspace.deviceID = UUID()
            workspace.state.areas = [target, other]
            cards = (0..<5).map(hidden)
        }

        func hidden(_ i: Int) -> JSON {
            .object(["id": .string(grants[i]), "generation": .string(i == 5 ? weatherGeneration : generation),
                     "hidden": .bool(true), "placeholder": .bool(false), "version": .number(1),
                     "name": .string(i == 3 ? "Studio" : i == 4 ? "Office" : ""), "size": .string("medium")])
        }

        func binding(_ i: Int) -> JSON {
            .object(["id": .string(grants[i]), "kind": .string("widget"), "entry": .string(entries[i].lowercased()),
                     "area": .string(target.id.uuidString), "installation": .string(i == 5 ? weather : calendar),
                     "name": .string(entries[i]), "version": .number(1), "enabled": .bool(true),
                     "configuredEnabled": .bool(true), "projects": .array([])])
        }

        func installation(_ id: String, _ version: String, _ title: String, _ areas: [Area], _ widgets: [String]) -> JSON {
            let definitions = widgets.map { JSON.object(["id": .string($0.lowercased()), "name": .string($0)]) }
            let templates = Dictionary(uniqueKeysWithValues: widgets.map {
                ($0.lowercased(), JSON.object(["legacyKind": .string(id == calendar ? "events" : "weather")]))
            })
            return .object([
                "id": .string(id), "generation": .string(version), "source": .string("github"), "official": .bool(true),
                "memberAreas": .array(areas.map { .string($0.id.uuidString) }), "widgetTemplates": .object(templates),
                "manifest": .object(["id": .string(title.lowercased()), "name": .string(title),
                                     "version": .string("1.0.0"), "widgets": .array(definitions)])
            ])
        }

        var catalog: JSON {
            let packages = [
                installation(calendar, generation, "Calendar", [target, other], Array(entries.prefix(4))),
                installation(notes, notesGeneration, "Notes", [target], []),
                installation(weather, weatherGeneration, "Weather", joined ? [other, target] : [other], ["Forecast"])
            ]
            let local = cards.indices.map { index in
                binding(index).updating("widgetLayout", cards.first { $0.fieldID == grants[index] })
            }
            // An over-inclusive catalog must not leak a source label or grant.
            let remote = binding(5).updating("id", .string(foreign)).updating("area", .string(other.id.uuidString))
                .updating("name", .string("Travel-only account"))
            return .object([
                "workspaceID": .string(workspaceID), "revision": .number(Double(revision)),
                "memberships": .bool(true), "componentsAlwaysOn": .number(1), "areaEnabled": .bool(true),
                "activationVersion": .number(1), "featureSwitchVersion": .number(1), "activity": .bool(true),
                "installations": .array(packages), "bindings": .array(local + [remote]),
                "widgetRevision": .number(Double(widgetRevision)),
                "widgetGrid": .object(["version": .number(2), "areaRevision": .number(Double(widgetRevision)),
                                       "columns": .number(Double(columns)), "items": .array(cards)])
            ])
        }

        func client() -> ComponentClient {
            ComponentClient(area: target.id) { [self] payload in
                let request = JSON.object(payload)
                requests.append(request)
                let action = request.text("action")
                let common = JSON.object(payload.filter {
                    ["workspaceID","area","generation","installation","activationVersion","revision","requestID"].contains($0.key)
                })
                try #require(request.text("area") == target.id.uuidString)
                if action == "page" {
                    let binding = request.text("binding")
                    try #require(cards.contains { $0.fieldID == binding && !$0.flag("hidden") })
                    throw URLError(.notConnectedToInternet)
                }
                if action == "catalog" {
                    switch layoutIssue {
                    case .legacyHost:
                        return catalog.updating("widgetGrid", nil).updating("componentsAlwaysOn", nil)
                    case .unverified:
                        return catalog.updating("widgetGrid", .object(["version": .number(2)]))
                    case nil: return catalog
                    }
                }
                if action == "widgetLayoutReceipt" && loseReceipt {
                    try #require(request["requestID"] == writes.last?["requestID"])
                    throw URLError(.notConnectedToInternet)
                }
                if action == "activity" { return .object(["items": .array([])]) }
                try #require(request.text("workspaceID") == workspaceID)
                try #require(request["revision"]?.intValue == revision)
                if action == "widgetLayout" {
                    try #require(request["widgetRevision"]?.intValue == widgetRevision)
                    let items = request.items("items")
                    try #require(items.map(\.fieldID).sorted() == cards.map(\.fieldID).sorted())
                    try await Task.sleep(for: .milliseconds(80))
                    cards = items.map { $0.updating("placeholder", .bool(false)) }
                    columns = try #require(request["columns"]?.intValue)
                    widgetRevision += 1
                    if loseReceipt { throw URLError(.networkConnectionLost) }
                    return common.updating("areaRevision", .number(Double(widgetRevision)))
                        .updating("widgetRevision", .number(Double(widgetRevision)))
                }
                try #require(!joined && request.text("installation") == weather && request.text("generation") == weatherGeneration)
                try #require(request["intent"] == .object(["timeZone": .string(TimeZone.current.identifier)]))
                if action == "activationPreview" {
                    let entry = binding(5).updating("status", .string("ready")).updating("history", .string("first"))
                    return common.updating("entries", .array([entry])).updating("featureSwitchVersion", .number(1))
                        .updating("digest", .string("verified-preview"))
                }
                try #require(action == "activate" && request.text("digest") == "verified-preview")
                joined = true
                cards.append(hidden(5))
                widgetRevision += 1
                return common.updating("revision", .number(Double(revision)))
                    .updating("bindings", .array([binding(5).updating("change", .string("created"))]))
                    .updating("datasets", .array([])).updating("pending", .array([]))
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_JOURNEY"] == "1"))
    func dashboardToAnotherAreasSampleAndBack() async throws {
        let app = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            app.finishLaunching()
        }
        let host = Host()
        let client = host.client()
        await client.refresh()
        let session = try #require(AreaSession(preview: host.workspace, client: client))
        let dashboard = AreaDashboard(workspace: host.workspace, area: host.target, session: session,
            selection: .dashboard, show: { _ in Issue.record("Unexpected navigation") },
            openChat: { _ in Issue.record("Unexpected chat") }, openSettings: { Issue.record("Unexpected settings") })
            .environment(\.appearsActive, true).desktopColors().background(Color(nsColor: .windowBackgroundColor))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 820),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: dashboard)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet {
                if let child = sheet.attachedSheet { sheet.endSheet(child) }
                window.endSheet(sheet)
            }
            window.close()
            session.invalidate()
        }

        try await press("edit-dashboard", in: window)
        try await wait("Open gallery") { window.attachedSheet != nil }
        let gallery = try #require(window.attachedSheet)
        let nav = "widget-gallery-nav-"
        try await wait("Calendar in sidebar") { button(nav + host.calendar, gallery) != nil }
        try await settle()
        #expect(button(nav + host.notes, gallery) == nil)
        #expect(button(nav + host.weather, gallery) == nil)
        try capture(gallery, "all")
        try await press(nav + host.calendar, in: gallery)
        try await settle()
        let list = try #require(scrollView(gallery))
        func card(_ i: Int, _ size: String, from area: Area) throws -> String {
            let catalog = WidgetGalleryCatalog(workspace: host.workspace, area: host.target, client: client)
            let row = try #require(catalog.definitions(installationID: nil, query: "").first {
                $0.area.id == area.id && $0.entryID == host.entries[i].lowercased()
            })
            return "widget-gallery-card-" + row.id + "-" + size
        }
        for (i, size) in ["small", "medium", "large"].enumerated() {
            let id = try card(i, size, from: host.target)
            try await reveal(id, in: gallery, list: list)
            let top = list.contentView.bounds.minY
            try click(id, in: gallery, badge: i == 1, twice: i == 2)
            try await wait("Confirm placement \(size)") { host.writes.count == i + 1 && !client.widgetLayout.busy }
            try await settle()
            #expect(window.attachedSheet === gallery)
            #expect(abs(top - list.contentView.bounds.minY) <= 1)
            #expect(client.widgetLayout.grid?[host.grants[i]]?.size.rawValue == size)
            #expect(client.widgetLayout.grid?[host.grants[i]]?.hidden == false)
            #expect(host.writes.count == i + 1)
        }
        try capture(gallery, "continuous")
        // A stale-choice notice has a Close button and would push the cards
        // down after a successful double click. Joining later is a positive
        // control for the same notice area.
        #expect(!hasAction("Close", in: gallery))
        let source = try card(3, "small", from: host.target)
        try await reveal(source, in: gallery, list: list)
        try await press(source, in: gallery)
        try await wait("Select a local source") { gallery.attachedSheet != nil }
        let picker = try #require(gallery.attachedSheet)
        try await settle()
        try capture(picker, "sources")
        for (index, source) in [(3, "Studio"), (4, "Office")] {
            let action = try #require(button("widget-gallery-source-" + host.grants[index], picker))
            let label = try #require(action.accessibilityLabel?())
            #expect(label.contains(source))
            #expect(label.contains(ccText("Add", "添加")))
        }
        #expect(button("widget-gallery-source-" + host.foreign, picker) == nil)
        try await press("widget-gallery-source-" + host.grants[4], in: picker)
        try await wait("Explicitly selected Office") { gallery.attachedSheet == nil && host.writes.count == 4 && !client.widgetLayout.busy }
        #expect(client.widgetLayout.grid?[host.grants[3]]?.hidden == true)
        #expect(client.widgetLayout.grid?[host.grants[4]]?.hidden == false)
        try await press("widget-gallery-all", in: gallery)
        try await settle()
        let all = try #require(scrollView(gallery))
        let forecast = try card(5, "medium", from: host.other)
        try await reveal(forecast, in: gallery, list: all)
        try capture(gallery, "travel")
        for confirm in [false, true] {
            let top = all.contentView.bounds.minY
            try await press(forecast, in: gallery)
            try await wait("Review joining") { gallery.attachedSheet != nil }
            let review = try #require(gallery.attachedSheet)
            try await wait("Activation preview") { button("activation-confirm", review) != nil }
            try await settle()
            try capture(review, "review")
            try await press(confirm ? "activation-confirm" : "area-join-cancel", in: review)
            try await wait("Return to gallery") { gallery.attachedSheet == nil && host.joined == confirm && !client.busy }
            try await settle()
            #expect(window.attachedSheet === gallery)
            #expect(host.writes.count == 4)
            #expect((button(nav + host.weather, gallery) != nil) == confirm)
            if !confirm {
                #expect(abs(top - all.contentView.bounds.minY) <= 1)
                #expect(!host.requests.contains { $0.text("action") == "activate" })
            }
        }
        try capture(gallery, "joined")
        #expect(hasAction("Close", in: gallery))
        #expect(client.widgetLayout.grid?[host.grants[5]]?.hidden == true)
        try await press(forecast, in: gallery)
        try await wait("Place only the target's grant") { host.writes.count == 5 && !client.widgetLayout.busy }
        try await settle()
        try capture(gallery, "placed")
        #expect(host.requests.count { $0.text("action") == "activate" } == 1)
        #expect(Set(host.writes.map { $0.text("requestID") }).count == 5)
        #expect(host.writes.map { $0.items("items").count { !$0.flag("hidden") } } == [1,2,3,4,5])
        #expect(!host.requests.contains { String(describing: $0).contains(host.foreign) })
        #expect(client.widgetLayout.grid?[host.grants[5]]?.hidden == false)
        try await press("widget-gallery-done", in: gallery)
        try await wait("Return to Dashboard") { window.attachedSheet == nil && button("edit-dashboard", window) != nil }
        let reader = host.client()
        await reader.refresh()
        reader.widgetLayout.setColumns(host.columns)
        #expect(reader.widgetLayout.grid == client.widgetLayout.grid)
        try await press("edit-dashboard", in: window)
        try await wait("Reopen gallery") { window.attachedSheet != nil }
        // The host applied this edit, but both the reply and its receipt
        // were lost. A catalog refresh alone must not announce success.
        let reopened = try #require(window.attachedSheet)
        let resize = try card(0, "medium", from: host.target)
        try await wait("Find placed Agenda") { button(resize, reopened) != nil }
        try await settle()
        host.loseReceipt = true
        try click(resize, in: reopened, badge: false, twice: true)
        try await wait("Identify unknown result") { client.widgetLayout.message != nil && !client.widgetLayout.busy }
        try await settle()
        #expect(hasAction("Reload", in: reopened))
        #expect(host.requests.count { $0.text("action") == "widgetLayoutReceipt" } == 1)
        #expect(host.writes.count == 6)
        try capture(reopened, "lost-receipt")
        host.workspace.state.areas = [host.other]
        try await wait("Losing target access dismisses gallery") { window.attachedSheet == nil }
        #expect(host.writes.count == 6)
        if let path = ProcessInfo.processInfo.environment["AIDES_WIDGET_JOURNEY_EVIDENCE"] {
            let log = host.requests.map { row in
                let placements = row.items("items").filter { !$0.flag("hidden") }.compactMap { item in
                    host.grants.firstIndex(of: item.fieldID).map { host.entries[$0] + " " + item.text("size") }
                }
                return ([row.text("action")] + placements).joined(separator: "  ")
            }
            try log.joined(separator: "\n").write(to: URL(fileURLWithPath: path).appending(path: "requests.txt"),
                                                 atomically: true, encoding: .utf8)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_JOURNEY"] == "1"))
    func visibleLegacyDashboardAndGalleryExplainReadOnlyUntilVerified() async throws {
        let app = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            app.finishLaunching()
        }
        let host = Host()
        host.cards[0] = host.cards[0].updating("hidden", .bool(false))
        host.layoutIssue = .legacyHost
        let client = host.client()
        await client.refresh()
        let session = try #require(AreaSession(preview: host.workspace, client: client))
        let dashboard = AreaDashboard(workspace: host.workspace, area: host.target, session: session,
            selection: .dashboard, show: { _ in Issue.record("Unexpected navigation") },
            openChat: { _ in Issue.record("Unexpected chat") }, openSettings: { Issue.record("Unexpected settings") })
            .environment(\.appearsActive, true).desktopColors().background(Color(nsColor: .windowBackgroundColor))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 820),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: dashboard)
        window.alphaValue = 0
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
            session.invalidate()
        }
        func displays(_ reason: WidgetLayoutQueue.ReadOnlyReason, in window: NSWindow) -> Bool {
            find(window) { node in
                node.accessibilityLabel?() == reason.message ||
                    ((node.accessibilityValue?() as Any?) as? String) == reason.message
            } != nil
        }
        try await wait("Visible legacy layout notice") { displays(.legacyHost, in: window) }
        #expect(client.widgetLayout.grid?.visible.count == 1)
        try capture(window, "legacy-dashboard")
        try await press("edit-dashboard", in: window)
        try await wait("Read-only gallery") { window.attachedSheet != nil }
        let gallery = try #require(window.attachedSheet)
        let catalog = WidgetGalleryCatalog(workspace: host.workspace, area: host.target, client: client)
        let row = try #require(catalog.definitions(installationID: host.calendar, query: "").first)
        let id = "widget-gallery-card-" + row.id + "-small"
        for reason in [WidgetLayoutQueue.ReadOnlyReason.legacyHost, .unverified] {
            host.layoutIssue = reason
            await client.refresh(force: true)
            try await wait("Layout notice in gallery") { displays(reason, in: gallery) }
            try await settle()
            let card = try #require(find(gallery) { $0.accessibilityIdentifier?() == id })
            let enabled = try #require(card.isAccessibilityEnabled?() as Bool?)
            #expect(!enabled)
            _ = card.accessibilityPerformPress?()
            try await settle()
            #expect(gallery.attachedSheet == nil && host.writes.isEmpty)
            try capture(gallery, reason == .legacyHost ? "legacy-gallery" : "unverified-gallery")
        }
        host.layoutIssue = nil
        await client.refresh(force: true)
        try await wait("Verified layout resumes editing") { button(id, gallery) != nil }
        #expect(!displays(.legacyHost, in: gallery) && !displays(.unverified, in: gallery))
        #expect(host.writes.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_JOURNEY"] == "1"))
    func feedbackCardsAnnounceDisabledAndSkipKeyboardNavigation() async throws {
        let app = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            app.finishLaunching()
        }
        let kinds: [WidgetGalleryCard.Kind] = [.added, .pending, .unavailable, .add]
        let states = ["Added", "Saving…", "Unavailable", "Add"]
        let sample = WidgetGallerySample(generation: "1", title: "Calendar", size: .small,
                                         component: "calendar", entry: "agenda", template: nil,
                                         preferences: ["en"], tables: [:])
        var pressed = [Int]()
        let row = HStack {
            ForEach(kinds.indices, id: \.self) { i in
                WidgetGalleryCard(sample: sample, geometry: WidgetGridGeometry(width: 384), target: "Coding",
                                  kind: kinds[i], status: states[i], identifier: "gallery-state-\(i)") {
                    pressed.append(i)
                }
            }
        }
        .environment(\.appearsActive, true).desktopColors().padding()
        .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: row)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        try await settle()
        try capture(window, "gallery-states")
        for i in kinds.indices {
            let card = try #require(find(window) { $0.accessibilityIdentifier?() == "gallery-state-\(i)" })
            #expect(card.accessibilityRole?() == .button)
            let enabled = try #require(card.isAccessibilityEnabled?() as Bool?)
            #expect(enabled == kinds[i].interactive, "\(states[i])")
            if !kinds[i].interactive { _ = card.accessibilityPerformPress?() }
        }
        try await settle()
        #expect(pressed.isEmpty)
        // The first three cards have no action. The first reachable keyboard
        // control must be Add, which must respond exactly once to each key.
        let first = try #require(host.nextValidKeyView)
        try #require(window.makeFirstResponder(first))
        try await settle()
        for (character, code) in [(" ", UInt16(49)), ("\r", UInt16(36))] {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: character, charactersIgnoringModifiers: character,
                    isARepeat: false, keyCode: code))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(pressed == [3, 3])
    }

    private func wait(_ stage: String, _ condition: () -> Bool) async throws {
        for _ in 0..<80 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(60))
        }
        try #require(condition(), "\(stage)")
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(360)) }

    private func button(_ id: String, _ window: NSWindow) -> AnyObject? {
        find(window) { item in
            item.accessibilityIdentifier?() == id && item.accessibilityRole?() == .button && item.isAccessibilityEnabled?() != false
        }
    }

    private func hasAction(_ key: LocalizedText, in window: NSWindow) -> Bool {
        find(window) { item in
            item.accessibilityRole?() == .button && item.accessibilityLabel?() == L10n.text(key)
        } != nil
    }

    private func find(_ window: NSWindow, matching: (AnyObject) -> Bool) -> AnyObject? {
        guard let view = window.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 24, y: 24)))
        var nodes = [view as AnyObject], seen = Set<ObjectIdentifier>()
        while let item = nodes.popLast(), seen.count < 1000 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            if matching(item) { return item }
            nodes += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return nil
    }

    private func press(_ id: String, in window: NSWindow) async throws {
        try await wait("Find \(id)") { button(id, window) != nil }
        let item = try #require(button(id, window))
        try #require(item.accessibilityPerformPress?() == true)
    }

    private func scrollView(_ window: NSWindow) -> NSScrollView? {
        guard let root = window.contentView else { return nil }
        var nodes = [root]
        while let node = nodes.popLast() {
            if let scroll = node as? NSScrollView, scroll.bounds.width > 400 { return scroll }
            nodes += node.subviews
        }
        return nil
    }

    private func reveal(_ id: String, in window: NSWindow, list: NSScrollView) async throws {
        for _ in 0..<22 {
            let clip = list.contentView
            let visible = window.convertToScreen(clip.convert(clip.bounds, to: nil))
            if let frame = button(id, window)?.accessibilityFrame?(), !frame.isEmpty, visible.contains(frame) { return }
            let offset = clip.bounds.minY
            clip.scroll(to: .init(x: 0, y: offset + clip.bounds.height / 2))
            list.reflectScrolledClipView(clip)
            try await Task.sleep(for: .milliseconds(140))
            if clip.bounds.minY == offset { break }
        }
        try await settle()
        try #require(button(id, window) != nil, "Reveal \(id)")
    }

    private func click(_ id: String, in window: NSWindow, badge: Bool, twice: Bool) throws {
        let bounds = try #require(button(id, window)?.accessibilityFrame?())
        let point = window.convertPoint(fromScreen: badge ? NSPoint(x: bounds.maxX - 23, y: bounds.maxY - 23)
                                                         : NSPoint(x: bounds.midX, y: bounds.midY))
        for count in 1...(twice ? 2 : 1) {
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: count, clickCount: count, pressure: 1))
                NSApp.sendEvent(event)
            }
        }
    }

    private func capture(_ window: NSWindow, _ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_WIDGET_JOURNEY_EVIDENCE"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let bytes = try #require(image.representation(using: .png, properties: [:]))
        try bytes.write(to: directory.appending(path: name + ".png"))
    }
}
#endif
