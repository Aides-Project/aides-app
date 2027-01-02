#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Hold synthetic peer polls open. Only the injected ComponentClient can return data.
private final class WidgetProbeSession: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

@MainActor
struct WidgetGridReadWindowTests {
    private typealias JSON = ComponentJSON

    @MainActor private final class Host {
        let workspaceID = UUID(), area = UUID()
        let generation = UUID().uuidString
        let movedSource = UUID().uuidString
        var items = [JSON]()
        var widgets = [String: JSON]()
        var rows = [[String]]()
        var actions = [String]()
        var pages = [String]()
        var invocations = [String]()
        var writes = 0

        init() {
            func add(_ id: String, _ row: Int, _ column: Int) {
                items.append(.object([
                    "id": .string(id + ":small"), "binding": .string(id), "generation": .string(generation), "version": .number(1),
                    "placeholder": .bool(false), "name": .string(""), "size": .string("small"),
                    "hidden": .bool(false), "order": .number(Double(items.count)),
                    "row": .number(Double(row)), "column": .number(Double(column))
                ]))
            }
            // A neutral origin avoids a child control consuming the mouse-down.
            add(movedSource, 0, 0)
            for row in 0..<6 {
                let pair = [UUID().uuidString, UUID().uuidString]
                rows.append(pair)
                for (index, id) in pair.enumerated() {
                    add(id, row, index + 2)
                    let card = JSON.object([
                        "id": .string(id), "area": .string(area.uuidString), "enabled": .bool(true),
                        "version": .number(1), "kind": .string("widget"), "installation": .string("package"),
                        "entry": .string("count"), "configuration": .object(["resource": .string("team")])
                    ])
                    widgets[id] = index == 0 ? card : card.updating("connector", .string("source"))
                        .updating("connectorVersion", .number(1))
                }
            }
        }

        var catalog: JSON {
            let revision = JSON.number(Double(writes + 1))
            let permitted = JSON.array([.string("count")])
            let operation = JSON.object([
                "id": .string("count"), "connection": .string("miro"), "availability": .array([.string("widget")]),
                "effects": .array([.string("read"), .string("outbound")]),
                "execution": .object(["adapter": .string("host"), "version": .number(1),
                    "capability": .string("service"), "action": .string("read"),
                    "profile": .object(["id": .string("miro")])])
            ])
            let definition = JSON.object(["operations": .array([operation]),
                "purposeUses": .object(["count": .array([.string("display")])])])
            let source = JSON.object([
                "id": .string("source"), "area": .string(area.uuidString), "installation": .string("package"),
                "kind": .string("connector"), "entry": .string("miro"), "connection": .string("account"),
                "version": .number(1), "enabled": .bool(true), "operations": permitted,
                "resources": .array([.string("team")])
            ])
            return .object([
                "workspaceID": .string(workspaceID.uuidString), "revision": .number(1),
                "widgetRevision": revision, "widgetGrid": .object(["version": .number(3),
                    "columns": .number(4), "areaRevision": revision, "items": .array(items)]),
                "installations": .array([.object(["id": .string("package"), "generation": .string(generation),
                    "connectors": .object(["miro": definition])])]),
                "bindings": .array([source] + rows.flatMap { $0.compactMap { widgets[$0] } }),
                "connections": .array([.object(["id": .string("account"), "entry": .string("miro"),
                    "installation": .string("package"), "serviceOperations": permitted])]),
                "accountAccess": .object(["account": .object(["status": .string("active")])])
            ])
        }

        func respond(_ fields: ComponentClient.Payload) throws -> JSON {
            let action = fields["action"]?.stringValue ?? ""
            actions.append(action)
            let id = fields["binding"]?.stringValue ?? ""
            switch action {
            case "catalog": return catalog
            case "page":
                pages.append(id)
                return .object(["page": .object([
                    "title": .string("Count"),
                    "layout": .array([.object(["type": .string("text"), "text": .string("Count")])]),
                    "dataSources": .array([.object(["id": .string("rows"), "operation": .string("count"),
                        "input": .object(["resource": .string("$state.resource")])])])
                ])])
            case "invoke":
                invocations.append(id)
                try #require(fields["readOnly"] == .bool(true) && fields["operation"] == .string("count"))
                return .object(["status": .string("ok"), "data": .object(["count": .number(3)])])
            case "widgetLayout":
                writes += 1
                let request = try #require(fields["items"]?.arrayValue)
                items = request.enumerated().map { index, value in
                    value.updating("name", .string("")).updating("order", .number(Double(index))).updating("placeholder", .bool(false))
                }
                return .object(["area": .string(area.uuidString), "requestID": fields["requestID"] ?? .null,
                    "areaRevision": .number(Double(writes + 1)), "widgetRevision": .number(Double(writes + 1))])
            default:
                throw ServerError.invalidResponse
            }
        }
    }

    private struct Dashboard: View {
        let host: Host
        let workspace: Workspace
        let client: ComponentClient
        let layout: WidgetLayoutQueue

        var body: some View {
            if let grid = layout.grid {
                WidgetGridViewport(layout: layout, grid: grid, geometry: .init(width: 784), title: { _ in "Count" }) { item in
                    if let binding = host.widgets[item.bindingID] {
                        BoundComponentPanel(workspace: workspace, client: client, item: binding, inbox: nil, scroll: nil,
                                            daySelection: .constant(nil), show: { _ in Issue.record("Unexpected navigation") },
                                            widgetTitle: "Count")
                            .environment(\.dashboardWidgetSize, item.size)
                    } else {
                        Color.gray
                    }
                }
                .frame(width: 784, height: 384)
                .environment(\.scenePhase, .active)
                .allowsWindowActivationEvents()
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_DRAG"] == "1"))
    func edgeScrollDefersOrdinaryAndServiceReadsUntilDrop() async throws {
        _ = NSApplication.shared
        let host = Host()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WidgetProbeSession.self]
        let session = URLSession(configuration: config)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.stopTestPeer(); session.invalidateAndCancel() }
        try await ServerClient.$testSession.withValue(session) {
            let cursor = SyncCursor(workspaceID: host.workspaceID, generation: UUID(), position: 0)
            try workspace.activateTestPeer(.init(state: AppState(), cursor: cursor, progress: []), device: UUID())
            let client = ComponentClient(area: host.area) { try host.respond($0) }
            defer { client.invalidate() }
            await client.refresh(force: true)
            for pair in host.rows {
                let ordinary = try #require(host.widgets[pair[0]])
                let service = try #require(host.widgets[pair[1]])
                try #require(client.serviceWidgetKind(ordinary) == nil)
                try #require(client.serviceWidgetKind(service) == .service)
            }
            try await drag(host: host, workspace: workspace, client: client)
        }
    }

    private func drag(host: Host, workspace: Workspace, client: ComponentClient) async throws {
        let layout = client.widgetLayout
        let initial = try #require(layout.grid)
        let view = NSHostingView(rootView: Dashboard(host: host, workspace: workspace, client: client, layout: layout))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }

        func findScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let scroll = findScroll(in: child) { return scroll }
            }
            return nil
        }
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(condition())
        }
        func send(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) async throws {
            let event = try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 384 - y),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(80))
        }

        let first = host.rows[0] + host.rows[1]
        try await wait { host.invocations.count >= first.count }
        try #require(host.pages.sorted() == first.sorted())
        try #require(host.invocations.sorted() == first.sorted())
        let scroll = try #require(findScroll(in: view))
        let baseline = host.actions
        try await send(.leftMouseDown, 92, 92)
        // Reach the extra landing row, revisit the initial cards and repeat.
        // The third row starts buffered but invisible, the last starts unmounted.
        for bottom in [true, false, true] {
            try await send(.leftMouseDragged, 292, bottom ? 382 : 2)
            try await wait { bottom ? scroll.contentView.bounds.minY >= 999 : scroll.contentView.bounds.minY <= 1 }
            try await Task.sleep(for: .milliseconds(200))
            try #require(host.actions == baseline)
            try #require(host.writes == 0 && layout.grid == initial)
        }
        try await send(.leftMouseUp, 292, 382)
        try await wait { !layout.busy && host.invocations.count >= first.count + 2 }
        try await Task.sleep(for: .milliseconds(300))
        let expected = first + host.rows[5]
        try #require(host.pages.sorted() == expected.sorted())
        try #require(host.invocations.sorted() == expected.sorted())
        try #require(host.writes == 1)
        try #require(layout.grid?[WidgetGridItem.instanceID(bindingID: host.movedSource, size: .small)]?.position == .init(row: 6, column: 1))
    }
}
#endif
