#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// The test releases a pending changes request on each synthetic commit. No
/// real connection, test clock, refresh trigger or forced redraw supplies data.
private final class WidgetEventPeer: URLProtocol, @unchecked Sendable {
    private final class Slot: @unchecked Sendable {
        let lock = NSLock()
        var value: WidgetEventPeer?
    }
    private static let slot = Slot()
    static var listener: WidgetEventPeer? {
        get { slot.lock.withLock { slot.value } }
        set { slot.lock.withLock { slot.value = newValue } }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.url?.path.hasSuffix("/sync/changes") == true {
            Self.listener = self
        }
    }
    override func stopLoading() {
        Self.slot.lock.withLock { if Self.slot.value === self { Self.slot.value = nil } }
    }

    @MainActor static func interrupt() throws {
        let current = try #require(listener)
        listener = nil
        current.client?.urlProtocol(current, didFailWithError: URLError(.networkConnectionLost))
    }

    @MainActor static func publish(_ page: SyncPage) throws {
        let current = try #require(listener)
        let url = try #require(current.request.url)
        listener = nil
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        current.client?.urlProtocol(current, didReceive: response, cacheStoragePolicy: .notAllowed)
        current.client?.urlProtocol(current, didLoad: try AppJSON.encoder().encode(page))
        current.client?.urlProtocolDidFinishLoading(current)
    }
}

@MainActor
@Suite(.serialized)
struct WidgetProjectionTests {
    private typealias JSON = ComponentJSON

    @Test func visibilityAndCalendarAreScopedToTheDependency() async throws {
        let values = WidgetProjections(), first = UUID(), second = UUID()
        let agenda = ComponentPublication.Source(access: "g", content: "1", calendar: true, shareable: true)
        let count = ComponentPublication.Source(access: "h", content: "1", calendar: false, shareable: true)
        values.publish(.init(revision: 1, widgetRevision: 1, sources: ["a": agenda, "b": count]))
        values.observe("a", reader: first, visible: true)
        values.observe("a", reader: second, visible: true)
        let a = values.value("a"), b = values.value("b")
        var reads = 0
        func read() async throws {
            _ = try await values.read("a", fields: ["requestID": .string(UUID().uuidString)], action: "page") {
                reads += 1
                return .object([:])
            }
        }
        try await read()
        values.observe("a", reader: first, visible: false)
        values.publish(.init(revision: 2, widgetRevision: 2, sources: ["a": agenda, "b": count]))
        try await read()
        #expect(reads == 1 && values.value("a") == a)
        let tomorrow = Date.now.addingTimeInterval(90_000)
        values.calendarChanged(now: tomorrow)
        let next = values.value("a")
        #expect(next != a && values.value("b") == b)
        try await read()
        values.calendarChanged(now: tomorrow)
        try await read()
        #expect(reads == 2 && values.value("a") == next)
        values.observe("a", reader: second, visible: false)
        values.observe("a", reader: first, visible: true)
        try await read()
        #expect(reads == 3)
        values.publish(nil)
        #expect(values.value("a") == nil && values.access("a") == nil)
    }

    @MainActor private final class Host {
        let area = UUID(), id = UUID().uuidString, workspace = UUID(), generation = UUID()
        var workbook = false
        var title: String?
        var failed = false, revoked = false
        var actions = [String]()
        let began = Date()
        var stage = "initial"
        var state: () -> String = { "-" }
        func record(_ event: String) {
            let elapsed = Int(Date().timeIntervalSince(began) * 1000)
            print("t=\(elapsed)ms \(event) stage=\(stage) cursor=\(position) \(state())")
        }
        var reads: Int { actions.filter { $0 == "invoke" }.count }
        var pages: Int { actions.filter { $0 == "page" }.count }
        var catalogs: Int { actions.filter { $0 == "catalog" }.count }
        var position: Int64 = 0
        var hold = false
        var delayed: CheckedContinuation<Void, Never>?
        func notice(_ content: Int, other: String = "") -> ComponentPublication {
            var sources: [String: ComponentPublication.Source] = [
                "other": .init(access: "other", content: other, calendar: false, shareable: true)
            ]
            if !revoked { sources[id] = .init(access: "access", content: String(content), calendar: !workbook, shareable: !workbook) }
            return .init(revision: revoked ? 2 : 1, widgetRevision: 1, sources: sources)
        }
        var cursor: SyncCursor { .init(workspaceID: workspace, generation: generation, position: position) }
        private func workbookResponse(_ action: String, _ fields: ComponentClient.Payload) throws -> JSON {
            switch action {
            case "catalog":
                let definition = try JSONDecoder().decode(JSON.self, from: Data(#"""
                {"resources":[{"id":"selected","type":"directory"}],"operations":[{
                  "id":"metric","availability":["widget"],"effects":["read"],"resources":["selected"],
                  "execution":{"adapter":"host","capability":"format","version":1,"action":"inspect","profile":{"id":"xlsx"}},
                  "input":{"properties":{"params":{"properties":{"metric":{"type":"boolean","enum":[true]}}}}}
                }]}
                """#.utf8))
                let package = JSON.object(["id": .string("book"), "connectors": .object(["summary": definition])])
                let source = JSON.object(["area": .string(area.uuidString), "id": .string("numbers"), "entry": .string("summary"),
                    "installation": .string("book"), "kind": .string("connector"), "enabled": .bool(true), "version": .number(3)])
                let widget = JSON.object(["id": .string(id), "area": .string(area.uuidString), "entry": .string("metric"),
                    "kind": .string("widget"), "installation": .string("book"), "version": .number(1),
                    "connector": .string("numbers"), "connectorVersion": .number(3), "enabled": .bool(true)])
                return .object(["revision": .number(1), "widgetRevision": .number(1),
                    "workspaceID": .string(workspace.uuidString), "installations": .array([package]),
                    "bindings": .array([widget, source])])
            case "page":
                if failed { throw ServerError.response(status: 403, message: "Workbook changed") }
                return try JSONDecoder().decode(JSON.self, from: Data(#"""
                {"page":{"title":"Workbook","size":"medium",
                "dataSources":[{"id":"metric","operation":"metric","input":{"params":{"metric":true}}}],
                "layout":[{"type":"stat","title":"Total","source":"metric","fields":["value"]}]}}
                """#.utf8))
            case "invoke":
                try #require(fields["readOnly"] == .bool(true) && fields["operation"] == .string("metric"))
                try #require(fields["input"] == .object(["params": .object(["metric": .bool(true)])]))
                let value = JSON.object(["value": .string("482"), "status": .string("literal")])
                return .object(["status": .string("ok"), "data": value.updating("result", value)])
            default:
                Issue.record("Unexpected worksheet request")
                throw ServerError.invalidResponse
            }
        }

        func respond(_ fields: ComponentClient.Payload) async throws -> JSON {
            let action = fields["action"]?.stringValue ?? ""
            actions.append(action)
            record(action)
            if workbook { return try workbookResponse(action, fields) }
            switch action {
            case "catalog":
                let binding: JSON = .object(["id": .string(id), "area": .string(area.uuidString),
                    "enabled": .bool(true), "entry": .string("agenda"), "version": .number(1),
                    "kind": .string("widget"), "installation": .string("package")])
                return .object(["revision": .number(revoked ? 2 : 1), "widgetRevision": .number(1),
                    "workspaceID": .string(workspace.uuidString), "installations": .array([]),
                    "bindings": .array(revoked ? [] : [binding])])
            case "page":
                return .object(["page": .object(["title": .string("Agenda"), "size": .string("medium"),
                    "refresh": .number(60), "emptyState": .string("No events"),
                    "dataSources": .array([.object(["id": .string("week"), "operation": .string("agenda"),
                        "input": .object([:])])]), "layout": .array([.object(["type": .string("list"),
                        "source": .string("week"), "fields": .array([.string("title"), .string("date")])])])])])
            case "invoke":
                try #require(fields["readOnly"] == .bool(true) && fields["operation"] == .string("agenda"))
                let rows: [JSON] = title.map { [.object(["title": .string($0), "date": .string("2027-01-01")])] } ?? []
                if hold {
                    hold = false
                    await withCheckedContinuation { delayed = $0 }
                }
                if failed { throw ServerError.invalidResponse }
                return .object(["status": .string("ok"), "data": .object([
                    "items": .array(rows), "count": .number(Double(rows.count))])])
            default:
                Issue.record("Unexpected action \(action)")
                throw ServerError.invalidResponse
            }
        }
    }

    private struct Dashboard: View {
        let workspace: Workspace
        let client: ComponentClient
        var body: some View {
            ScrollView {
                if let binding = client.bindings.first {
                    HStack(alignment: .top, spacing: 16) {
                        ForEach([WidgetGridSize.small, .medium, .large], id: \.self) { size in
                            BoundComponentPanel(workspace: workspace, client: client, item: binding, inbox: nil, scroll: nil,
                                                daySelection: .constant(nil), show: { _ in Issue.record("Unexpected navigation") },
                                                widgetTitle: "Agenda")
                                .environment(\.dashboardWidgetSize, size)
                                .padding(12)
                                .frame(width: size == .small ? 176 : 368, height: size == .large ? 368 : 176,
                                       alignment: .topLeading)
                                .background(.background, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }.padding(16)
                } else { Text(verbatim: "No access") }
            }
            .frame(width: 990, height: 420)
            .componentRefresh(workspace, client: client, publications: true)
            .environment(\.scenePhase, .active)
        }
    }
    private func nodes(in window: NSWindow) -> [AnyObject] {
        guard let view = window.contentView else { return [] }
        view.layoutSubtreeIfNeeded()
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = view.accessibilityHitTest(window.convertPoint(toScreen: NSPoint(x: 90, y: 326)))
        var queue: [AnyObject] = [view], elements = [AnyObject]()
        var seen = Set<ObjectIdentifier>()
        while let node = queue.popLast() {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            elements.append(node)
            queue += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return elements
    }

    private func label(_ node: AnyObject) -> String {
        if let text = node.accessibilityLabel?(), !text.isEmpty { return text }
        if let text = node.accessibilityTitle?(), !text.isEmpty { return text }
        if node.accessibilityRole?() == .staticText, let text: String = node.accessibilityValue?() { return text }
        return ""
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_WIDGET_OUTPUT"] != nil))
    func snapshotAndUpdatesFlowFromPairedSubscriptionToThreeSizes() async throws {
        try await run(workbook: false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_WIDGET_OUTPUT"] != nil))
    func pinnedCellRemainsUntilTheFileChanges() async throws {
        try await run(workbook: true)
    }

    private func run(workbook: Bool) async throws {
        _ = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            NSApp.finishLaunching()
        }
        let host = Host()
        host.workbook = workbook
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WidgetEventPeer.self]
        let session = URLSession(configuration: config)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer {
            workspace.stopTestPeer()
            session.invalidateAndCancel()
            WidgetEventPeer.listener = nil
        }
        try await ServerClient.$testSession.withValue(session) {
            try workspace.activateTestPeer(.init(state: AppState(), cursor: host.cursor, progress: [],
                                                 components: host.notice(0)), device: UUID())
            if workbook { workspace.files.board.host = UUID() }
            host.state = {
                "session=\(workspace.connectionRevision) interrupted=\(workspace.connectionError != nil) pub=\(workspace.componentPublication?.revision ?? -1)"
            }
            let client = ComponentClient(area: host.area) { try await host.respond($0) }
            defer { client.invalidate() }
            try await verify(host, workspace, client)
        }
    }

    private func verify(_ host: Host, _ workspace: Workspace, _ client: ComponentClient) async throws {
        let view = NSHostingView(rootView: Dashboard(workspace: workspace, client: client)
            .desktopColors().background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: CGSize(width: 990, height: 420)),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = view
        window.orderBack(nil)
        window.displayIfNeeded()
        defer {
            host.delayed?.resume()
            host.delayed = nil
            window.close()
        }
        func labels() -> [String] { nodes(in: window).map { label($0) }.filter { !$0.isEmpty } }
        func count(_ title: String) -> Int { labels().filter { $0.contains(title) }.count }
        func wait(_ step: String, _ ready: () -> Bool) async throws {
            for _ in 0..<140 {
                view.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            print("Unmet: \(step), actions=\(host.actions), content=\(labels()), listening=\(WidgetEventPeer.listener != nil)")
            print("frame=\(view.frame), AX=\(nodes(in: window).map { String(describing: $0.accessibilityRole?()) })")
            try capture("unmet-" + step)
            try #require(ready(), "\(step)")
        }
        func capture(_ name: String) throws {
            let root = try #require(ProcessInfo.processInfo.environment["AIDES_WIDGET_OUTPUT"])
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let bytes = try #require(image.representation(using: .png, properties: [:]))
            try bytes.write(to: URL(fileURLWithPath: root).appending(path: name + ".png"), options: .withoutOverwriting)
            print("state=\(name), pages=\(host.pages), reads=\(host.reads), AX=\(labels())")
        }
        func emit(_ notice: ComponentPublication?, reconnect: Bool = false) async throws {
            try await wait("Subscription") { WidgetEventPeer.listener != nil }
            host.stage = host.revoked ? "revocation" : (notice == nil ? "unrelated" : "change")
            if reconnect { host.stage = "reconnect" }
            host.position += 1
            try WidgetEventPeer.publish(.init(cursor: host.cursor, revision: 0, hasMore: false, reset: false,
                commits: [.init(position: host.position, previousRevision: 0, revision: 0, events: [], patches: [],
                                invalidate: false)], components: notice))
            try await wait("Next subscription") { WidgetEventPeer.listener != nil }
        }
        func idle() async throws {
            let before = host.actions
            let seconds = Int(ProcessInfo.processInfo.environment["AIDES_WIDGET_IDLE_SECONDS"] ?? "") ?? 0
            host.stage = host.failed ? "failure-idle" : "idle"
            host.record("begin")
            let connection = workspace.connectionRevision
            var remaining = seconds
            while remaining >= 15 {
                try await Task.sleep(for: .seconds(15))
                remaining -= 15
                let cursor = host.cursor
                try await wait("Subscription") { WidgetEventPeer.listener != nil }
                try WidgetEventPeer.publish(.init(cursor: cursor, revision: 0, hasMore: false,
                    reset: false, commits: [], components: nil))
                try await wait("Continued") { WidgetEventPeer.listener != nil }
                host.record("unchanged")
                #expect(workspace.connectionRevision == connection && workspace.connectionError == nil)
                let url = try #require(WidgetEventPeer.listener?.request.url)
                let after = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }
                #expect(after?.value == cursor.token)
                #expect(host.actions == before)
            }
            try await Task.sleep(for: .milliseconds(300) + .seconds(remaining))
            host.record("end")
            #expect(host.actions == before)
            print("idle=\(seconds)s delta=\(host.actions.count - before.count)")
        }
        if host.workbook {
            try await wait("Workbook") { count("482") == 3 }
            let widget = try #require(client.bindings.first)
            #expect(client.usesCellMetric(widget))
            let requests = host.actions
            try await Task.sleep(for: .milliseconds(6_100))
            try capture("cell-idle")
            #expect(count("482") == 3 && host.actions == requests)
            host.failed = true
            try await emit(host.notice(1))
            try await wait("Workbook changed") { count("482") == 0 && host.pages > 3 }
            try capture("cell-invalidated")
            #expect(host.reads == 3 && !host.actions.contains("revision"))
            return
        }
        try await wait("Empty") { count("No events") == 3 }
        try capture("empty")
        #expect(host.pages == 1 && host.reads == 1)
        host.title = "Amber"
        try await emit(host.notice(1))
        try await wait("First") { count("Amber") == 3 }
        try capture("insert")
        try await emit(nil)
        try await emit(host.notice(1, other: "unrelated"))
        try await idle()
        #expect(host.pages == 2 && host.reads == 2)
        host.hold = true
        host.title = "Superseded"
        try await emit(host.notice(2))
        try await wait("Read pending") { host.delayed != nil }
        host.title = "Indigo"
        try await emit(host.notice(3))
        try await wait("Replacement") { count("Indigo") == 3 }
        host.delayed?.resume()
        host.delayed = nil
        try await Task.sleep(for: .milliseconds(120))
        #expect(count("Indigo") == 3 && count("Superseded") == 0)
        try capture("update")
        host.title = nil
        try await emit(host.notice(4))
        try await wait("Remove") { count("No events") == 3 }
        try capture("delete")
        host.failed = true
        try await emit(host.notice(5))
        try await wait("Failure") { host.reads == 6 && count("No events") == 0 }
        try await Task.sleep(for: .milliseconds(160))
        try capture("failure")
        try await idle()
        host.failed = false
        host.title = "Orchid"
        try await emit(host.notice(6))
        try await wait("Recovery") { count("Orchid") == 3 }
        #expect(host.reads == 7 && host.pages == 7 && host.catalogs == 1)
        host.stage = "disconnect"
        try WidgetEventPeer.interrupt()
        try await wait("Disconnected") {
            workspace.connectionError != nil && count("No access") == 1 && count("Orchid") == 0
        }
        host.record("interrupted")
        #expect(host.reads == 7 && host.pages == 7 && host.catalogs == 1)
        host.title = "Violet"
        try await emit(host.notice(7), reconnect: true)
        try await wait("Reconnected") {
            workspace.connectionError == nil && count("Violet") == 3 && count("Orchid") == 0
        }
        host.record("recovered")
        #expect(host.reads == 8 && host.pages == 8 && host.catalogs == 2)
        host.revoked = true
        try await emit(host.notice(8))
        try await wait("Revoked") { count("No access") == 1 && count("Violet") == 0 }
        try capture("revoked")
        host.record("revoked")
        #expect(host.reads == 8 && host.pages == 8 && host.catalogs == 3)
        #expect(!host.actions.contains("revision"))
    }
}
#endif
