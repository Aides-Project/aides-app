import AidesCore
import AppKit
import SwiftUI

/// Short polling is reserved for exactly one native, read-only system source.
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
        self.epoch = client.epoch
        self.pageBinding = binding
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
            guard binding == pageBinding, client.epoch == epoch, current() else { throw CancellationError() }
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
                  let rows = data["items"]?.arrayValue, (1...(widget ? 1 : 12)).contains(rows.count)
            else { throw ServerError.response(status: 403, message: L10n.text("Device unavailable. Check access and reconnect.")) }
            display(page, [source.fieldID: data])
            try await sleep(.seconds(widget ? 15 : 5))
        }
    }
}

/// There is no independent timer. SwiftUI cancels the entire read, including
/// a pending response, when the visible grant, tab or workspace changes.
struct ComponentSystemMonitor: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    let navigate: (String) -> Bool

    @ViewState private var onScreen = false
    @ViewState private var inViewport = false
    @ViewState private var restart = UUID()
    @ViewState private var displayed: SystemMonitorSession?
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
            Text(ccText("Check the workspace connection.", "请检查工作区连接。"))
        } else if let target = client.systemTarget(for: binding) {
            let presence = workspace.presence(of: target.device)
            Label(workspace.deviceLabel(target.device), systemImage: "desktopcomputer")
            switch presence {
            case .unknown:
                Text(L10n.text("Device status is unavailable. Check this Mac’s connection."))
                Button(L10n.text("Retry")) { workspace.files.registration.retry() }
                    .buttonStyle(.desktopFlat).disabled(workspace.files.registration.checking)
            case .checking: Text(verbatim: presence.label)
            case .unsupported: Text(L10n.text("Update Aides on the target Mac to manage its access."))
            case .unregistered: Text(L10n.text("Reconnect the selected Mac to register its capabilities."))
            case .offline: Text(L10n.text("The target Mac is offline. Reconnect it and try again."))
            case .online:
                Text(ccText("Check system monitoring access on the selected Mac and in Area settings.",
                            "请检查所选 Mac 上的系统监控许可和领域设置中的访问权限。"))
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

    private var heading: some View {
        Text(verbatim: alias).desktopUIFont(binding.text("kind") == "widget" ? .title3 : .title2, weight: .semibold)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
    }

    var body: some View {
        let active = session
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if let destination {
                    Button { _ = navigate(destination) } label: { heading }.help(L10n.text("Open view"))
                } else { heading }
                ComponentSourceButton(workspace: workspace, client: client, binding: binding,
                                      deviceLabel: active.map { workspace.deviceLabel($0.target.device) })
                Button { restart = UUID() } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly).help(L10n.text("Reload")).disabled(active == nil || (page == nil && failure == nil))
            }.buttonStyle(.plain)
            if let active {
                Label(workspace.deviceLabel(active.target.device), systemImage: "desktopcomputer")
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
                }
            } catch {
                guard !Task.isCancelled, session == active else { return }
                clear()
                displayed = active
                failure = L10n.error(error.localizedDescription)
            }
        }
        .onDisappear { clear() }
    }

    private func clear() {
        displayed = nil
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
