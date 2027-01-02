#if DEBUG
import AidesCore
import AppKit
import SwiftUI
@testable import AidesDesktop

/// Owned by one paired XCTest subprocess. Script requests inspect existing
/// window projections only. They never advance a cursor or refresh a catalog.
@Observable @MainActor
final class PairedCenterWindows {
    private let workspace: Workspace
    private let center: CenterModel
    private var areaID: UUID
    private var navigation = WorkspaceNavigation()
    private var lease: AreaSession?
    private var panels = [NSPanel]()
    private var dashboardWidth: CGFloat?

    init(server: ServerClient, initial: SyncBootstrap, area: UUID, local: Bool) throws {
        _ = NSApplication.shared
        let workspace = Workspace()
        self.workspace = workspace
        areaID = area
        center = CenterModel(workspace: workspace, client: ComponentClient(workspace: workspace, area: nil))
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        try workspace.activateLoopbackPeer(initial, using: server, local: local)
        center.start(on: .installed)
        navigation.navigate(to: .area(area))
        present(WorkspaceComponents(workspace: workspace, review: .constant(nil), model: center))
        present(Reader(owner: self))
    }

    func close() {
        // A pending observation can outlive the test's ephemeral TLS session.
        // Tear down both area windows and their subscriptions before invalidation.
        workspace.stopTestPeer()
        for panel in panels {
            panel.contentView = nil
            panel.close()
        }
        panels.removeAll()
    }

    private func present(_ content: some View) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 990, height: 710),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: content.frame(width: 990, height: 710))
        panel.orderBack(nil)
        panels.append(panel)
    }

    private struct Reader: View {
        @Bindable var owner: PairedCenterWindows

        var body: some View {
            let workspace = owner.workspace
            let scope = ChatSession(workspace).map { AreaScope(id: owner.areaID, session: $0) }
            Group {
                if let lease = owner.lease, lease.scope == scope,
                   let area = workspace.state.areas.first(where: { $0.id == owner.areaID }) {
                    VStack {
                        AreaComponentsSection(workspace: workspace, area: area, client: lease.client) { _ in }
                        AreaDashboard(workspace: workspace, area: area, session: lease,
                                      selection: owner.navigation.page, show: { owner.navigation.show($0) },
                                      openSettings: {})
                            .frame(width: owner.dashboardWidth)
                    }
                } else { ProgressView() }
            }
            .modifier(AreaSubscription(workspace: workspace, scope: scope,
                                       lease: $owner.lease, navigation: $owner.navigation))
        }
    }

    func observe(_ message: ComponentJSON) throws -> ComponentJSON {
        if message.flag("loadIndex") {
            guard !center.loading, !center.checking else { throw ServerError.invalidResponse }
            Task { await center.load(force: true) }
        }
        if let id = UUID(uuidString: message.text("area")) {
            guard workspace.state.areas.contains(where: { $0.id == id }) else { throw ServerError.invalidResponse }
            areaID = id
            navigation.navigate(to: .area(id))
        }
        if message.flag("openPage") {
            guard let page = lease?.client.destinations().first else { throw ServerError.invalidResponse }
            navigation.show(.component(page.id))
        }
        if message.flag("dashboard") { navigation.show(.dashboard) }
        func count(_ n: Int?) -> ComponentJSON { .number(Double(n ?? -1)) }
        let chats = workspace.state.chats
        var info: ComponentClient.Payload = [
            "connected": .bool(workspace.isConnected), "interrupted": .bool(workspace.connectionError != nil),
            "local": .bool(workspace.isLocalMode), "state": count(workspace.state.revision),
            "preferences": count(workspace.state.settings.preferenceRevision),
            "models": count(workspace.state.models.count), "requests": count(workspace.state.metrics.requests),
            "projects": count(workspace.state.projects.count), "chats": count(chats.count),
            "messages": count(chats.reduce(0) { $0 + $1.messages.count }),
            "archives": count(chats.filter { $0.archivedAt != nil }.count),
            "center": count(center.client.revision), "installed": count(center.installed.count),
            "joined": count(center.installed.first?.memberNames.count ?? 0),
            "indexUnavailable": .bool(center.failure != nil),
            "loading": .bool(center.loading), "checking": .bool(center.checking),
            "checkFailed": .bool(center.checkFailure != nil),
            "windows": count(panels.filter { $0.contentView?.window === $0 }.count)
        ]
        if let lease, lease.scope.id == areaID, let current = ChatSession(workspace), lease.scope.session == current {
            let client = lease.client
            info["revision"] = count(client.revision)
            info["layout"] = count(client.widgetRevision)
            info["members"] = count(client.members.count)
            info["enabled"] = .bool(client.areaEnabled)
            info["bindings"] = count(client.bindings.count)
            info["datasets"] = count(client.datasets.count)
            info["rules"] = count(client.rules.count)
            info["automationResults"] = count(client.rules.filter { $0["result"] != nil }.count)
            info["pages"] = count(client.destinations().count)
            info["pageOpen"] = .bool(client.destinations().contains { .component($0.id) == navigation.page })
            let visible = DashboardWidgetAccess.visible(client)
            info["widgets"] = count(visible.count)
            info["repair"] = count(visible.filter { DashboardWidgetAccess.needsRepair($0, in: client) }.count)
            if let request = message["grid"] {
                info["grid"] = try inspectGrid(request, queue: client.widgetLayout)
            }
        }
        return .object(info)
    }

    /// Drive the same queue as the Dashboard. A width change must reach it via
    /// SwiftUI's geometry observation. Polling never rereads the server.
    private func inspectGrid(_ request: ComponentJSON, queue: WidgetLayoutQueue) throws -> ComponentJSON {
        if let width = request["width"]?.intValue {
            guard (400...990).contains(width) else { throw ServerError.invalidResponse }
            dashboardWidth = CGFloat(width)
        }
        var accepted = [ComponentJSON]()
        for operation in request.items("edits") {
            let id = operation.text("id")
            let result: Bool
            switch operation.text("action") {
            case "place":
                guard let size = WidgetGridSize(rawValue: operation.text("size")) else { throw ServerError.invalidResponse }
                result = queue.place(id, size: size)
            case "move":
                guard let row = operation["row"]?.intValue, let column = operation["column"]?.intValue,
                      let token = UUID(uuidString: operation.text("token")) else { throw ServerError.invalidResponse }
                result = queue.move(id, to: .init(row: row, column: column), token: token)
            case "hide": result = queue.hide(id)
            default: throw ServerError.invalidResponse
            }
            accepted.append(.bool(result))
        }
        let rows = (queue.grid?.items ?? []).map { item -> ComponentJSON in
            var row: ComponentClient.Payload = [
                "id": .string(item.id), "name": .string(queue.name(item.id)),
                "hidden": .bool(item.hidden), "size": .string(item.size.rawValue)
            ]
            if let p = item.position {
                row["row"] = .number(Double(p.row))
                row["column"] = .number(Double(p.column))
            }
            return .object(row)
        }
        return .object([
            "columns": .number(Double(queue.grid?.columns ?? 0)), "items": .array(rows),
            "accepted": .array(accepted), "pending": .array(queue.pending.sorted().map(ComponentJSON.string)),
            "canEdit": .bool(queue.canEdit), "busy": .bool(queue.busy),
            "warning": .bool(queue.message != nil), "token": .string(queue.token.uuidString)
        ])
    }
}
#endif
