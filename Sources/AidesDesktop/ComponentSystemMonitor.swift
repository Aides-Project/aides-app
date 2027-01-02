import AidesCore
import AppKit
import SwiftUI

private enum MonitorHelp {
    static var binding: String {
        L10n.text("Check the connector and its selected Mac in Area settings.")
    }

    static var update: String {
        L10n.text("Update Aides on the target Mac.")
    }
}

/// Only the dedicated system view follows a sample stream. Widgets consume one snapshot.
/// A component cannot enlist other data sources or change the interval.
struct SystemMonitorSession: Equatable {
    let epoch: UUID
    private let pageBinding: ComponentJSON
    let target: SystemSelection
    let operation: String
    let restart: UUID
    let widget: Bool

    @MainActor init?(client: ComponentClient, binding: ComponentJSON, profiles: [DeviceProfile],
                     visible: Bool, connected: Bool, restart: UUID) {
        let kind = binding.text("kind")
        guard visible, connected, client.areaEnabled, client.bindings.contains(binding), ["view", "widget"].contains(kind),
              binding.flag("enabled"), binding.items("projects").isEmpty,
              binding["widgetLayout"]?.flag("hidden") != true,
              let target = client.systemTarget(for: binding), target.available(in: profiles),
              let connector = client.systemConnector(for: binding),
              let package = client.installations.first(where: { $0.fieldID == binding.text("installation") }),
              let operation = SystemSelection.operation(in: package["connectors"]?[connector.text("entry")]),
              operation["resources"] == .array([.string("startup")]),
              operation["effects"] == .array([.string("read")]), operation.strings("availability").contains(kind),
              connector.strings("operations").contains(operation.fieldID) else { return nil }
        self.epoch = kind == "widget" ? client.widgetValue(binding) : client.epoch
        self.pageBinding = binding.updating("widgetLayout", nil)
        self.target = target
        self.operation = operation.fieldID
        self.restart = restart
        self.widget = kind == "widget"
    }

    @MainActor
    func poll(client: ComponentClient, binding: ComponentJSON, current: () -> Bool,
              sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
              display: (ComponentPage, [String: ComponentJSON]) -> Void) async throws {
        func check() throws {
            try Task.checkCancellation()
            guard binding.updating("widgetLayout", nil) == pageBinding,
                  (widget ? client.widgetValue(binding) : client.epoch) == epoch, current() else { throw CancellationError() }
        }
        try check()
        let response = try await client.pageRequest("page", binding: binding)
        try check()
        let item = client.installations.first { $0.fieldID == binding.text("installation") }
        let page = try ComponentPage(response["page"] ?? .null, assets: response["assets"]?.objectValue ?? [:],
                                     tables: item?["locales"]?.objectValue ?? [:], preferences: client.componentPreferences)
        guard page.sources.count == 1, let source = page.sources.first, source.text("operation") == operation,
              source["input"] == nil || source["input"] == .object([:]), page.content.items("actions").isEmpty
        else { throw ComponentPage.Invalid.unsupported }
        while true {
            try check()
            let result = try await client.pageRequest("invoke", binding: binding, fields: [
                "operation": .string(operation), "source": .string(source.fieldID), "input": .object([:]),
                "readOnly": .bool(true), "requestID": .string(UUID().uuidString)
            ])
            try check()
            guard result.text("status") == "ok", let data = result["data"],
                  let rows = data["items"]?.arrayValue, (widget ? rows.count <= 1 : (1...12).contains(rows.count))
            else {
                let message = L10n.text("Device unavailable. Check access and reconnect.")
                if widget, result.text("status") != "denied" { throw StorageError(message) }
                throw ServerError.response(status: 403, message: message)
            }
            display(page, [source.fieldID: data])
            if widget { return }
            try await sleep(.seconds(5))
        }
    }
}

/// A widget receives one snapshot, never the view's history. Even a richer
/// response may only contribute metrics declared by this particular page.
struct SystemMonitorWidgetFace {
    let title: String
    let size: WidgetGridSize
    let presentation: WidgetPresentation?

    func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
        WidgetFaceModel(title: title, size: size, state: state, message: message, presentation: presentation)
    }

    static func failure(_ error: Error) -> (state: WidgetFaceState, message: String) {
        switch error {
        case ServerError.response(401, _), ServerError.response(403, _):
            (.denied, MonitorHelp.binding)
        case is ComponentPagePresentation.ReviewRequired:
            (.setup, L10n.text("Check the binding"))
        default:
            (.error, L10n.text("Device unavailable. Check access and reconnect."))
        }
    }

    func snapshot(page: ComponentPage, data: [String: ComponentJSON], device: String,
                  locale: Locale = L10n.locale) -> WidgetFaceModel {
        guard page.sources.count == 1, let source = page.sources.first?.fieldID,
              let items = data[source]?["items"]?.arrayValue, items.count <= 1 else { return status(.error) }
        guard let raw = items.first else { return status(.empty, page.emptyMessage) }
        func visibleFields(_ nodes: [ComponentJSON]) -> Set<String> {
            var keys = Set<String>()
            for node in nodes {
                if node.text("source") == source { keys.formUnion(node.strings("fields")) }
                keys.formUnion(visibleFields(node.items("children")))
            }
            return keys
        }
        let fields = visibleFields(page.controls)
        guard let row = SystemMetricDisplay.values(data, page: page, locale: locale)[source]?.items("items").first
        else { return status(.error) }
        let timestamp = fields.contains("timestamp") && ISO8601DateFormatter().date(from: raw.text("timestamp")) != nil
            ? row["timestamp"]?.stringValue : nil
        let timeRow = size == .medium && (presentation?.maxRows(for: size) ?? 3) >= 3
        var rows: [WidgetFaceRow] = []
        if fields.contains("cpuPercent"), SystemSample.CPU(rawValue: raw.text("cpuStatus")) != nil {
            let cpu = page.copy.message("metric.cpuPercent") ?? "CPU"
            rows.append(.init(title: cpu + " (" + device + ")", value: row.text("cpuPercent"),
                              detail: timeRow ? nil : timestamp))
        }
        if fields.contains("pressure"), SystemSample.Pressure(rawValue: raw.text("pressure")) != nil {
            let pressure = page.copy.message("metric.pressure") ?? L10n.text("Memory pressure")
            rows.append(.init(title: pressure, value: row.text("pressure")))
        }
        guard !rows.isEmpty else { return status(.error) }
        if timeRow, let timestamp {
            rows.append(.init(title: page.copy.message("metric.timestamp") ?? L10n.text("Sample time"),
                              value: timestamp))
        }
        if size == .large, fields.contains("device"), ["host", "paired"].contains(raw.text("device")) {
            rows.append(.init(title: page.copy.message("metric.device") ?? "Mac", value: row.text("device")))
        }
        return WidgetFaceModel(title: title, size: size, rows: rows, presentation: presentation)
    }
}

/// There is no independent timer. SwiftUI cancels the entire read, including
/// a pending response, when the binding, tab or workspace changes.
struct ComponentSystemMonitor: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    let navigate: (String) -> Bool

    @Environment(\.dashboardWidgetSize) private var widgetSize
    @Environment(\.dashboardWidgetPresentation) private var widgetPresentation
    @Environment(\.dashboardWidgetTitle) private var widgetTitle
    @ViewState private var widgetFailure: WidgetFaceState = .error
    @ViewState private var onScreen = false
    @ViewState private var inViewport = false
    @ViewState private var restart = UUID()
    @ViewState private var displayed: SystemMonitorSession?
    @ViewState private var sampleDeadline: Date?
    @ViewState private var page: ComponentPage?
    @ViewState private var data: [String: ComponentJSON] = [:]
    @ViewState private var failure: String?
    @ViewState private var fields = ComponentJSON.object([:])

    private var connected: Bool {
        workspace.isConnected && workspace.connectionError == nil &&
            !workspace.hasPendingTransition && !workspace.isConnectionBusy
    }

    private var session: SystemMonitorSession? {
        guard connected, let target = client.systemTarget(for: binding),
              workspace.presence(of: target.device) == .online else { return nil }
        return SystemMonitorSession(client: client, binding: binding, profiles: workspace.systemMonitorProfiles,
            visible: onScreen && inViewport, connected: connected, restart: restart)
    }

    @ViewBuilder private var unavailable: some View {
        if !connected {
            Text(L10n.text("Check the workspace connection."))
        } else if let target = client.systemTarget(for: binding) {
            let presence = workspace.presence(of: target.device)
            Label(workspace.deviceLabel(target.device), systemImage: workspace.deviceSymbol(target.device))
            switch presence {
            case .unknown:
                Text(L10n.text("Device status is unavailable. Check this Mac’s connection."))
                Button(L10n.text("Retry")) { workspace.files.registration.retry() }
                    .buttonStyle(.desktopFlat).disabled(workspace.files.registration.checking)
            case .checking: Text(verbatim: presence.label)
            case .unsupported: Text(MonitorHelp.update)
            case .unregistered: Text(L10n.text("Reconnect the selected Mac to register its capabilities."))
            case .offline: Text(L10n.text("The target Mac is offline. Reconnect it and try again."))
            case .online: Text(MonitorHelp.binding)
            }
        } else {
            Text(L10n.text("Check the binding"))
        }
    }

    private var destination: String? {
        guard displayed != nil, displayed == session, binding.text("kind") == "widget", let entry = page?.content["target"]?.stringValue,
              ComponentPage.destination(entry, from: binding, in: client.pages("view")) != nil else { return nil }
        return entry
    }

    private func widgetModel(active: SystemMonitorSession?, presence: DevicePresence?) -> WidgetFaceModel {
        let face = SystemMonitorWidgetFace(title: widgetTitle ?? alias, size: widgetSize, presentation: widgetPresentation)
        guard connected else { return face.status(.offline, L10n.text("Check the workspace connection.")) }
        guard onScreen && inViewport else { return face.status(.loading) }
        guard let active else {
            switch presence {
            case nil: return face.status(.setup, L10n.text("Check the binding"))
            case .unknown: return face.status(.error, L10n.text("Device status is unavailable. Check this Mac’s connection."))
            case .checking: return face.status(.loading, DevicePresence.checking.label)
            case .unsupported: return face.status(.setup, MonitorHelp.update)
            case .unregistered: return face.status(.setup, L10n.text("Reconnect the selected Mac to register its capabilities."))
            case .offline: return face.status(.offline, L10n.text("The target Mac is offline. Reconnect it and try again."))
            case .online: return face.status(.denied, MonitorHelp.binding)
            }
        }
        if displayed == active, page != nil, sampleDeadline.map({ $0 <= .now }) ?? true {
            return face.status(.empty, L10n.text("No recent check"))
        }
        if displayed == active, let failure { return face.status(widgetFailure, failure) }
        guard displayed == active, let page else { return face.status(.loading, L10n.text("Reading system metrics…")) }
        return face.snapshot(page: page, data: data, device: workspace.deviceLabel(active.target.device))
    }

    private func widget(_ active: SystemMonitorSession?) -> some View {
        let presence = connected ? client.systemTarget(for: binding).map { workspace.presence(of: $0.device) } : nil
        let model = widgetModel(active: active, presence: presence)
        let open: (() -> Void)? = destination.map { entry in
            { if destination == entry { _ = navigate(entry) } }
        }
        return WidgetFace(model: model, open: open)
    }

    private var heading: some View {
        Text(verbatim: alias).desktopUIFont(.title2, weight: .semibold)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
    }

    private func panel(_ active: SystemMonitorSession?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                heading
                ComponentSourceButton(workspace: workspace, client: client, binding: binding,
                                      deviceLabel: active.map { workspace.deviceLabel($0.target.device) })
                Button { restart = UUID() } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly).help(L10n.text("Reload")).disabled(active == nil || (page == nil && failure == nil))
            }.buttonStyle(.plain)
            if let active {
                Label(workspace.deviceLabel(active.target.device), systemImage: workspace.deviceSymbol(active.target.device))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
                if displayed == active, let failure {
                    Text(failure).foregroundStyle(DesktopWarning()).textSelection(.enabled)
                } else if displayed == active, let page {
                    ComponentRenderer(page: page, data: SystemMetricDisplay.values(data, page: page),
                        state: $fields, result: nil, perform: { _,_ in },
                        navigate: { _ = navigate($0) }, binding: binding, refresh: { restart = UUID() })
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel(L10n.text("Reading system metrics…"))
                }
            } else if onScreen && inViewport {
                unavailable.desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        let active = session
        Group {
            if binding.text("kind") == "widget" { widget(active) }
            else { panel(active) }
        }
        .background { MonitorWindowVisibility { onScreen = $0 }.allowsHitTesting(false).accessibilityHidden(true) }
        .onScrollVisibilityChange(threshold: 0.001) { inViewport = $0 }
        .task(id: active) {
            guard !Task.isCancelled, session == active else { return }
            clear()
            guard let active else { return }
            do {
                try await active.poll(client: client, binding: binding, current: { session == active }) { loaded, data in
                    if page == nil { fields = loaded.content["state"] ?? .object([:]) }
                    displayed = active
                    page = loaded
                    self.data = data
                    if active.widget {
                        sampleDeadline = Self.deadline(data)
                        if sampleDeadline == nil { self.data = [:] }
                    }
                }
            } catch {
                guard !Task.isCancelled, session == active else { return }
                clear()
                displayed = active
                if active.widget {
                    let issue = SystemMonitorWidgetFace.failure(error)
                    widgetFailure = issue.state
                    failure = issue.message
                } else {
                    failure = L10n.error(error.localizedDescription)
                }
            }
        }
        .task(id: sampleDeadline) {
            guard let sampleDeadline else { return }
            do { try await Task.sleep(for: .seconds(max(0, sampleDeadline.timeIntervalSinceNow))) }
            catch { return }
            if self.sampleDeadline == sampleDeadline { data = [:] }
        }
        .onDisappear { clear() }
    }

    static func deadline(_ data: [String: ComponentJSON]) -> Date? {
        guard data.count == 1, let stamp = data.values.first?.items("items").first?["timestamp"]?.stringValue,
              let instant = ISO8601DateFormatter().date(from: stamp) else { return nil }
        return instant.addingTimeInterval(15)
    }

    private func clear() {
        displayed = nil
        sampleDeadline = nil
        page = nil
        data = [:]
        fields = .object([:])
        failure = nil
    }
}

/// Viewport callbacks alone cannot detect a minimized or covered window.
struct MonitorWindowVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) { view.changed = changed }

    final class Observer: NSView {
        var changed: ((Bool) -> Void)?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            NotificationCenter.default.removeObserver(self)
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(didChange(_:)),
                    name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            update()
        }

        @objc private func didChange(_ notification: Notification) { update() }

        private func update() {
            Task { @MainActor [weak self] in
                guard let self else { return }
                changed?(window?.occlusionState.contains(.visible) == true && window?.isVisible == true &&
                         window?.isMiniaturized == false)
            }
        }
    }
}
