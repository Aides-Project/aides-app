import AidesCore
import SwiftUI

/// A confirmation belongs to one authenticated client, installation and
/// workspace revision. In particular, an update may keep the installation ID.
@MainActor
struct CenterManagementScope: Equatable {
    let session: ComponentUpdateHost
    let revision: Int
    let package: ComponentJSON
    let workspaceID: ComponentJSON?

    init?(_ package: ComponentJSON, host: ComponentUpdateHost?, client: ComponentClient) {
        guard let host, let revision = client.revision,
              let current = CenterAreaStatus.current(package, in: client) else { return nil }
        let id = client.catalog?["workspaceID"]
        if let expected = host.workspace, let actual = id {
            guard UUID(uuidString: actual.stringValue ?? "") == expected else { return nil }
        }
        self.session = host
        self.revision = revision
        self.package = current
        self.workspaceID = id
    }

    func matches(host: ComponentUpdateHost?, client: ComponentClient) -> Bool {
        session == host && client.revision == revision && client.catalog?["workspaceID"] == workspaceID &&
        CenterAreaStatus.current(package, in: client) != nil
    }

    func setMembership(_ joined: Bool, area: UUID, host: ComponentUpdateHost?,
                       inventory: ComponentClient, scoped: ComponentClient) async throws {
        guard inventory.area == nil, inventory.project == nil, inventory.supportsMembership,
              scoped.area == area, scoped.project == nil, scoped.supportsMembership,
              matches(host: host, client: inventory), matches(host: host, client: scoped),
              let row = CenterAreaStatus.current(package, in: scoped),
              package["memberAreas"]?.arrayValue != nil, row["memberAreas"] == package["memberAreas"],
              scoped.isMember(row) != joined, !joined || package.canJoinArea else {
            throw ServerError.response(status: 409, message: "Reload before saving.")
        }
        try await scoped.setMembership(row, joined: joined, at: revision)
    }

    enum Change {
        case policy(String)
        case uninstall
    }

    func perform(_ change: Change, host: ComponentUpdateHost?, inventory: ComponentClient) async throws -> ComponentJSON {
        guard inventory.area == nil, inventory.project == nil, matches(host: host, client: inventory) else {
            throw ServerError.response(status: 409, message: "Reload before saving.")
        }
        var fields: ComponentClient.Payload = ["installation": .string(package.fieldID)]
        switch change {
        case .policy(let value):
            guard package.isOfficial, ["manual", "notify", "auto"].contains(value), package.text("updatePolicy") != value
            else { throw ServerError.invalidResponse }
            fields["updatePolicy"] = .string(value)
            return try await inventory.change("policy", fields, at: revision)
        case .uninstall:
            return try await inventory.change("uninstall", fields, at: revision)
        }
    }
}

struct CenterManage: View {
    let item: CenterItem
    let width: CGFloat
    @Environment(CenterModel.self) private var model
    @ViewState private var busy = false
    @ViewState private var removal: CenterManagementScope?
    @ViewState private var accounts: CenterManagementScope?
    @ViewState private var failure: String?

    private var host: ComponentUpdateHost? { ComponentUpdateHost.current(model.workspace) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let package = item.installation, let scope = CenterManagementScope(package, host: host, client: model.client) {
                CenterAreas(scope: scope, manage: true, busy: $busy)
                installation(scope)
                if model.client.connections.contains(where: { $0.text("installation") == package.fieldID }) {
                    Button(L10n.text("Connected accounts")) { accounts = scope }
                        .accessibilityIdentifier("center-accounts")
                }
                if let failure {
                    Text(verbatim: failure).foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
                }
                Divider()
                Button(L10n.text("Uninstall…"), role: .destructive) { removal = scope }
                    .accessibilityIdentifier("center-uninstall")
            } else {
                Text(L10n.text("This installation changed. Reopen the component to continue."))
                Button(L10n.text("Reload")) { Task { await model.load() } }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(.desktopFlat)
        .disabled(busy || !model.connected || model.loading || model.client.busy || model.checking)
        .onChange(of: host) { removal = nil; accounts = nil; failure = nil }
        .onChange(of: item.id) { removal = nil; accounts = nil; failure = nil }
        .onChange(of: model.client.revision) { removal = nil }
        .sheet(isPresented: Binding(get: { accounts != nil }, set: { if !$0 { accounts = nil } }),
               onDismiss: { reload() }) {
            if let accounts {
                CenterSettingsPanel(name: accounts.package.componentName) {
                    ComponentSettings(workspace: model.workspace, accountsFor: accounts.package)
                }
            }
        }
        .alert(L10n.text("Uninstall component?"),
               isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { scope in
            Button(L10n.text("Uninstall"), role: .destructive) { write(scope, .uninstall) }
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { scope in
            Text(verbatim: uninstallSummary(scope))
        }
    }

    private func installation(_ scope: CenterManagementScope) -> some View {
        let package = scope.package
        return VStack(alignment: .leading, spacing: 0) {
            Text(ccText("Workspace installation", "工作区安装"))
                .desktopUIFont(.title3, weight: .semibold).accessibilityAddTraits(.isHeader)
            CenterDetailFact(label: ccText("Version", "版本"),
                             value: package["manifest"]?.text("version") ?? "—", width: width)
            Divider()
            CenterDetailFact(label: L10n.text("Workspace host"), value: model.hostName, width: width)
            Divider()
            CenterDetailFact(label: ccText("Source", "来源"), value: package.sourceLabel, width: width)
            if !package.canJoinArea {
                Text(verbatim: package.componentSummary).foregroundStyle(DesktopWarning())
            }
            if package.isOfficial {
                Divider()
                policy(scope).padding(.vertical, 12)
                if item.needsUpdate || item.status == "repair" || package.flag("invalid") {
                    Button(package.flag("invalid") || item.status == "repair" ? L10n.text("Repair…") : L10n.text("Update…")) {
                        model.review(item)
                    }
                    .disabled(model.readOnly || item.entry == nil || !["available", "repair"].contains(item.status))
                    .accessibilityIdentifier("center-review-update")
                }
            } else {
                Text(L10n.text("Existing package · Updates unavailable"))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
            }
            DisclosureGroup(L10n.text("Package details")) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: package.fieldID)
                    Text(verbatim: "SHA-256 · " + package.text("digest"))
                    if let target = OfficialInstallRequest.installed(package),
                       let url = AidesSite.marketplace(target.id) {
                        Link(L10n.text("View in Marketplace"), destination: url).desktopLink()
                    }
                    if package.text("source") == "github", let url = AidesSite.source(package.text("repository")) {
                        Link(package.text("repository"), destination: url).desktopLink()
                    }
                }
                .desktopUIFont(.callout).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }.padding(.top, 14)
        }
    }

    @ViewBuilder private func policy(_ scope: CenterManagementScope) -> some View {
        let package = scope.package
        if let value = package["updatePolicy"]?.stringValue, ["manual","notify","auto"].contains(value) {
            VStack(alignment: .leading, spacing: 6) {
                Picker(ccText("Update policy", "更新策略"), selection: Binding(get: { value }, set: { choice in
                    if choice != value { write(scope, .policy(choice)) }
                })) {
                    Text(L10n.text("Automatic")).tag("auto")
                    Text(L10n.text("Notify")).tag("notify")
                    Text(L10n.text("Manual")).tag("manual")
                }.desktopSelectionControl()
                    .accessibilityIdentifier("component-update-policy-" + package.fieldID)
                Text(verbatim: package.componentUpdatePolicyDescription)
                    .desktopUIFont(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text(ccText("Update policy unavailable on this host.", "当前主机未提供更新策略。"))
                .desktopUIFont(.callout).foregroundStyle(.secondary)
        }
    }

    private func reload() {
        guard model.connected else { return }
        Task { await model.load() }
    }

    private func uninstallSummary(_ scope: CenterManagementScope) -> String {
        let package = scope.package
        let areas = Set(package.strings("memberAreas") + package.strings("areas"))
        var lines = [package.trustedPackageLabel, model.hostName]
        let names = areas.map { id in
            model.workspace.state.areas.first { $0.id.uuidString == id }?.name ?? id
        }.sorted()
        if !names.isEmpty { lines.append(L10n.text("Area") + " · " + names.joined(separator: " · ")) }
        if let count = package["bindingCount"]?.intValue {
            lines.append(L10n.text("Bindings") + " · " + String(count))
        }
        lines.append(ccText("This removes the component, connections, bindings and automations from all Areas. Datasets and imported copies stay in the workspace. To use them again, configure access in an Area. Revoke third-party access separately with the provider.",
                            "将从所有领域移除该组件、连接、绑定和自动化。数据集与导入的副本保留在工作区，再次使用时需在领域内配置访问权限。如需撤销第三方授权，请前往服务商处操作。"))
        return lines.joined(separator: "\n")
    }

    private func write(_ scope: CenterManagementScope, _ change: CenterManagementScope.Change) {
        guard !busy, !model.client.busy, !model.loading, !model.checking else { return }
        busy = true
        failure = nil
        Task {
            defer { busy = false }
            guard scope.matches(host: host, client: model.client), model.current?.id == item.id,
                  item.installation?["generation"] == scope.package["generation"] else { reload(); return }
            do {
                let result = try await scope.perform(change, host: host, inventory: model.client)
                guard scope.session == host else { return }
                if case .uninstall = change, result.flag("cleanupPending") {
                    model.workspace.error = ccText("Connection cleanup is pending. Check Settings → Accounts.",
                                                   "连接清理尚未完成。请查看设置 → 账户。")
                }
            } catch {
                guard scope.session == host else { return }
                failure = ccText("The change could not be confirmed. Check the refreshed installation before trying again.",
                                 "未能确认操作结果。请先核对刷新后的安装状态，再决定是否重试。")
            }
            // Read back after success, revision conflicts and lost receipts. Never replay a write.
            await model.load()
            if case .uninstall = change, scope.session == host, model.current?.id == item.id,
               model.client.revision != nil, !model.client.installations.contains(where: { $0.fieldID == scope.package.fieldID }) {
                model.navigate(.installed)
            }
        }
    }
}

struct CenterAccess: View {
    let item: CenterItem
    @Environment(CenterModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ccText("Actual access", "实际访问范围")).desktopUIFont(.title3, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            if !model.connected || model.client.revision == nil {
                Text(L10n.text("Reconnect in Settings → Server to manage components."))
            } else if let package = item.installation {
                if let scope = CenterManagementScope(package, host: .current(model.workspace), client: model.client) {
                    CenterAreas(scope: scope, manage: false, busy: .constant(false))
                    Button(ccText("Manage Areas", "管理领域")) { model.tab = .manage }
                        .buttonStyle(.desktopFlat)
                } else { Text(L10n.text("This installation changed. Reopen the component to continue.")) }
            } else {
                Text(ccText("Installing adds the component to this workspace. Choose resources, accounts and permissions separately in each Area. Actions follow that Area’s approval settings.",
                            "安装仅添加组件。每个领域分别选择数据来源、连接账户并授权。执行时沿用该领域的审批设置。"))
                    .desktopContentFont().fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CenterSettingsPanel<Content: View>: View {
    let name: String
    @ViewBuilder var content: () -> Content
    @Environment(CenterModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var history = History(entry: .component)

    private enum Page: Hashable {
        case component
        case accounts(AccountLocation?)
    }
    private typealias History = ManagementHistory<Page>
    private var workspace: Workspace { model.workspace }
    private var back: History.Departure? { history.target(.back, available: available) }
    private var forward: History.Departure? { history.target(.forward, available: available) }

    private func available(_ page: Page) -> Bool {
        if case .accounts(let location) = page {
            guard let id = workspace.currentWorkspaceID, workspace.componentAccountChannel != nil else { return false }
            return location == nil || location?.workspace == id
        }
        return true
    }

    private func leave(_ target: History.Departure, discard: Bool = false) {
        guard history.leave(target, discarding: discard, available: available) else { return }
        if target == .close { dismiss() }
    }

    var body: some View {
        VStack(spacing: 0) {
            ManagementToolbar(compact: false, title: history.page == .component ? name : L10n.text("Accounts"),
                              showSidebar: {}, done: { leave(.close) },
                              back: { if let back { leave(back) } }, forward: { if let forward { leave(forward) } },
                              canBack: back != nil, canForward: forward != nil, identifier: "component-settings")
                .disabled(history.blocked)
            Divider()
            switch history.page {
            case .component: content()
            case .accounts(let location):
                SettingsAccounts(workspace: workspace, location: location) { next in
                    if next == nil, let previous = history.previous(ifMatching: .accounts(nil)) {
                        leave(.revisit(previous))
                    } else {
                        leave(.page(.accounts(next)))
                    }
                }
            }
        }
        .environment(\.accountNavigation, AccountNavigation { id, connection in
            guard id == workspace.currentWorkspaceID else { return }
            leave(.page(.accounts(connection.map { AccountLocation(workspace: id, destination: .connection($0)) })))
        })
        .buttonStyle(.desktopFlat)
        .onExitCommand { leave(back ?? .close) }
        .managementDraftGuard(dirty: $history.dirty, blocked: $history.blocked, pending: $history.pending) {
            leave($0, discard: true)
        }
        .managementSheetSize()
    }
}
