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
              scoped.isMember(row) != joined, !joined || package.acceptsNewBindings else {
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
            guard package.acceptsOfficialUpdates,
                  ["manual", "notify", "auto"].contains(value), package.text("updatePolicy") != value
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
    @ViewState private var accounts: CenterManagementScope?
    @ViewState private var failure: String?

    private var host: ComponentUpdateHost? { ComponentUpdateHost.current(model.workspace) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let package = item.installation, let scope = CenterManagementScope(package, host: host, client: model.client) {
                installation(scope)
                if let failure {
                    Text(verbatim: failure).foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
                }
                Divider()
                CenterAreas(scope: scope, manage: true, busy: $busy)
            } else {
                Text(L10n.text("This installation changed. Reopen the component to continue."))
                Button(L10n.text("Reload")) { Task { await model.load(force: true) } }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(.desktopFlat)
        .disabled(busy || !model.connected || model.loading || model.client.busy || model.checking)
        .preference(key: SettingsBusyKey.self, value: busy)
        .onChange(of: host) { accounts = nil; failure = nil }
        .onChange(of: item.id) { accounts = nil; failure = nil }
        .sheet(isPresented: Binding(get: { accounts != nil }, set: { if !$0 { accounts = nil } }),
               onDismiss: { reload() }) {
            if let accounts {
                CenterSettingsPanel(name: accounts.package.componentName) {
                    ComponentSettings(workspace: model.workspace, accountsFor: accounts.package)
                }
            }
        }
    }

    private func installation(_ scope: CenterManagementScope) -> some View {
        let package = scope.package
        return VStack(alignment: .leading, spacing: 0) {
            Text(L10n.text("Workspace installation"))
                .desktopUIFont(.title3, weight: .semibold).accessibilityAddTraits(.isHeader)
            CenterDetailFact(label: L10n.text("Workspace host"), value: model.hostName, width: width)
            if !package.canJoinArea {
                let reason = package.flag("invalid")
                    ? L10n.text("The host could not verify this installation.")
                    : package.componentSummary
                Text(verbatim: reason).foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
            }
            if package.isRetiredInstallation {
                Text(verbatim: package.retirementNotice).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            } else if package.isOfficial {
                if item.needsUpdate || item.status == "repair" || package.flag("invalid") {
                    updateAction(package).padding(.vertical, 6)
                }
                policy(scope).padding(.vertical, 6)
            } else {
                Text(L10n.text("Updates are unavailable for this installation."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if model.client.connections.contains(where: { $0.text("installation") == package.fieldID }) {
                Button(L10n.text("Connected accounts")) { accounts = scope }
                    .accessibilityIdentifier("center-accounts")
                    .padding(.vertical, 6)
            }
            Divider().padding(.vertical, 10)
            CenterUninstallButton(item: item, origin: .manage)
            packageDetails(package).padding(.top, 14)
        }
    }

    @ViewBuilder private func updateAction(_ package: ComponentJSON) -> some View {
        if !model.readOnly, item.entry != nil, ["available", "repair"].contains(item.status) {
            Button(package.flag("invalid") || item.status == "repair" ? L10n.text("Repair…") : L10n.text("Review update")) {
                model.review(item)
            }
            .accessibilityIdentifier("center-review-update")
        } else {
            SettingsActions {
                Text(L10n.text("No verified replacement is available. Reload the signed catalog to check again."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                Button(L10n.text("Reload")) { Task { await model.load(force: true) } }
            }
        }
    }

    private func packageDetails(_ package: ComponentJSON) -> some View {
        DisclosureGroup(L10n.text("Package details")) {
            VStack(alignment: .leading, spacing: 0) {
                let source = package.isOfficial ? L10n.text("Official") :
                    (package.text("source") == "local" ? L10n.text("Local") : L10n.text("Community"))
                CenterDetailFact(label: L10n.text("Source"), value: source, width: width)
                if package.text("source") == "github", !package.text("repository").isEmpty {
                    CenterDetailFact(label: L10n.text("Repository"), value: package.text("repository"), width: width)
                }
                CenterDetailFact(label: L10n.text("Installation ID"), value: package.fieldID, width: width)
                if !package.text("digest").isEmpty {
                    CenterDetailFact(label: "SHA-256", value: package.text("digest"), width: width)
                }
                SettingsActions {
                    if let url = package.packageMarketplaceURL {
                        Link(L10n.text("View in Marketplace"), destination: url).desktopLink()
                    }
                    if let url = package.packageRepositoryURL {
                        Link(L10n.text("View repository"), destination: url).desktopLink()
                    }
                }
            }
            .desktopUIFont(.callout).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func policy(_ scope: CenterManagementScope) -> some View {
        let package = scope.package
        if let value = package["updatePolicy"]?.stringValue, ["manual","notify","auto"].contains(value) {
            ComponentUpdatePolicyField(item: package, location: .center) { choice in
                if choice != value { savePolicy(choice, scope: scope) }
            }
        } else {
            Text(L10n.text("Update policy unavailable on this host."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
    }

    private func reload() {
        guard model.connected else { return }
        Task { await model.load() }
    }

    private func savePolicy(_ choice: String, scope: CenterManagementScope) {
        guard !busy, !model.client.busy, !model.loading, !model.checking else { return }
        busy = true
        failure = nil
        Task {
            defer { busy = false }
            guard scope.matches(host: host, client: model.client), model.current?.id == item.id,
                  item.installation?["generation"] == scope.package["generation"] else { reload(); return }
            do {
                _ = try await scope.perform(.policy(choice), host: host, inventory: model.client)
                guard scope.session == host else { return }
            } catch {
                guard scope.session == host else { return }
                failure = L10n.text("The change could not be confirmed. Check the refreshed installation before trying again.")
            }
            // Read back after success, revision conflicts and lost receipts. Never replay a write.
            await model.load()
        }
    }
}

struct CenterAccess: View {
    let item: CenterItem
    @Environment(CenterModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("Actual access")).desktopUIFont(.title3, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            if !model.connected || model.client.revision == nil {
                Text(L10n.text("Reconnect in Settings → Server to manage components."))
            } else if let package = item.installation {
                if let scope = CenterManagementScope(package, host: .current(model.workspace), client: model.client) {
                    CenterAreas(scope: scope, manage: false, busy: .constant(false))
                } else { Text(L10n.text("This installation changed. Reopen the component to continue.")) }
            } else {
                Text(L10n.text("Installation alone grants no access. Choose an Area and review permissions before enabling. Actions follow that Area’s approval settings."))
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
        .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace),
                              disabled: history.blocked || history.pending != nil) { leave(.close) }
        .managementSheetSize()
    }
}
