import AidesCore
import SwiftUI

struct CenterAreaClientProvider: Sendable {
    let make: @MainActor @Sendable (UUID) -> ComponentClient
}

extension EnvironmentValues {
    @Entry var centerAreaClient: CenterAreaClientProvider?
}

struct CenterAreas: View {
    let scope: CenterManagementScope
    let manage: Bool
    @Binding var busy: Bool
    @Environment(CenterModel.self) private var model
    @Environment(\.desktopPalette) private var palette
    @Environment(\.componentSetupNavigation) private var navigation
    @Environment(\.centerAreaClient) private var factory
    @ViewState private var areas: [UUID: ComponentClient] = [:]
    @ViewState private var activity: [UUID: [ComponentJSON]] = [:]
    @ViewState private var services: ComponentCapabilityServices?
    @ViewState private var creating = false
    @ViewState private var configuring: Area?
    @ViewState private var change: MembershipChange?
    @ViewState private var failure: String?
    @ViewState private var preferred: UUID?
    @ViewState private var serial = UUID()

    private struct MembershipChange {
        let area: Area
        let scope: CenterManagementScope
        let summary: String
    }

    private struct Key: Equatable {
        let scope: CenterManagementScope
        let members: [UUID]
        let serial, activityStamp: UUID
    }

    private var workspace: Workspace { model.workspace }
    private var host: ComponentUpdateHost? { ComponentUpdateHost.current(workspace) }
    private var package: ComponentJSON { scope.package }
    private var target: ComponentSetupTarget? {
        ComponentSetupTarget(package, device: scope.session.device, reset: scope.session.reset, alternatives: model.client.installations)
    }
    private var membershipKnown: Bool {
        model.client.supportsMembership && package["memberAreas"]?.arrayValue != nil
    }
    private var source: UUID? { preferred ?? model.sourceArea }
    private var rows: [Area] {
        workspace.state.areas.sorted { a, b in
            if (a.id == source) != (b.id == source) { return a.id == source }
            if member(a) != member(b) { return member(a) }
            return a.sortOrder < b.sortOrder
        }
    }
    private func member(_ area: Area) -> Bool {
        membershipKnown && package.strings("memberAreas").contains(area.id.uuidString)
    }

    var body: some View {
        let members = rows.filter(member)
        let key = Key(scope: scope, members: members.map(\.id), serial: serial, activityStamp: model.client.activityStamp)
        VStack(alignment: .leading, spacing: 10) {
            if manage {
                Text(L10n.text("Areas")).desktopUIFont(.title3, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                if let limit = services?.serviceLimit {
                    Text(verbatim: limit).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
            }
            if !membershipKnown {
                Text(L10n.text("Update the App Server to manage Area components."))
            } else {
                if (!manage || package.isRetiredInstallation) && members.isEmpty {
                    Text(L10n.text("This component has not been added to an Area."))
                        .foregroundStyle(DesktopSecondary())
                }
                if rows.isEmpty && manage && !package.isRetiredInstallation {
                    Text(L10n.text("Create an Area, then choose whether to add this component."))
                        .foregroundStyle(DesktopSecondary())
                }
                if let failure {
                    Text(verbatim: failure).foregroundStyle(DesktopWarning())
                }
                VStack(alignment: .leading, spacing: 0) {
                    let displayed = manage && !package.isRetiredInstallation ? rows : members
                    ForEach(displayed) { area in
                        if area.id != displayed.first?.id { Divider().padding(.leading, 32) }
                        areaRow(area)
                    }
                }
                if manage && package.acceptsNewBindings {
                    Button { creating = true } label: {
                        Label(L10n.text("New Area"), systemImage: "plus")
                    }.accessibilityIdentifier("setup-new-area")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: key) { await readMembers(key) }
        .task(id: scope) {
            services = nil
            guard manage, package.canJoinArea else { return }
            let current = await ComponentCapabilityServices.load(item: package, client: model.client, workspace: workspace)
            guard !Task.isCancelled, scope.matches(host: host, client: model.client) else { return }
            services = current
        }
        .buttonStyle(.desktopFlat)
        .onDisappear { clear() }
        .onChange(of: scope) { change = nil; failure = nil }
        .onChange(of: package["generation"]) { configuring = nil }
        .onChange(of: host) { clear(); change = nil; configuring = nil; creating = false }
        .sheet(isPresented: $creating) {
            NewAreaSheet(workspace: workspace) { id in
                guard scope.session == host else { return }
                preferred = id
                reload()
            }
        }
        .onChange(of: rows.map(\.id), initial: true) {
            if let preferred, let area = rows.first(where: { $0.id == preferred }), target != nil {
                configuring = area
                self.preferred = nil
            }
            if let configuring, !rows.contains(where: { $0.id == configuring.id }) { self.configuring = nil }
        }
        .onChange(of: preferred) { _, id in
            if let id, let area = rows.first(where: { $0.id == id }), target != nil {
                configuring = area
                preferred = nil
            }
        }
        .sheet(item: $configuring, onDismiss: reload) { area in
            if let target {
                CenterSettingsPanel(name: target.name + L10n.text(" in ") + target.subtitle(area: area.name)) {
                    ComponentSettings(workspace: workspace, areaID: area.id, installationID: package.fieldID, setup: target) { page in
                        guard target.valid(in: workspace), scope.session == host, configuring?.id == area.id else { return }
                        configuring = nil
                        navigation?.open(area.id, page)
                    }
                    .environment(\.areaFeatureRequest, member(area) ? area.id : nil)
                    .environment(\.areaComponentRemoved) { areaID, id in
                        guard areaID == configuring?.id, id == package.fieldID, scope.session == host else { return }
                        configuring = nil
                    }
                }
            }
        }
        .alert(L10n.text("Remove from Area?"),
               isPresented: Binding(get: { change != nil }, set: { if !$0 { change = nil } }),
               presenting: change) { request in
            Button(AreaComponentRemoval.label, role: .destructive) { apply(request) }
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { request in
            Text(verbatim: request.summary)
        }
    }

    private func areaRow(_ area: Area) -> some View {
        let joined = member(area)
        let client = areas[area.id]
        let current = client.flatMap { scope.matches(host: host, client: $0) ? $0 : nil }
        let pending = activity[area.id]
        let status = current.map { CenterAreaStatus.verified(package, client: $0, pending: pending) }
        return VStack(alignment: .leading, spacing: 9) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    areaName(area, joined: joined, status: status)
                    Spacer(minLength: 12)
                    actions(area, joined: joined, status: status).fixedSize()
                }.fixedSize()
                VStack(alignment: .leading, spacing: 8) {
                    areaName(area, joined: joined, status: status)
                    SettingsActions { actions(area, joined: joined, status: status) }
                }
            }
            if joined, let current, let status {
                if status == .legacyRestriction {
                    Button(L10n.text("Reload")) { reload() }
                } else if !manage {
                    ForEach(current.bindings.filter { $0.text("installation") == package.fieldID }, id: \.fieldID) { grant in
                        CenterGrant(client: current, package: package, grant: grant, pending: pending)
                    }
                } else if package.canJoinArea && status != .unknown && status != .notAdded {
                    destinations(current, area: area, status: status)
                }
            }
            if joined && (client != nil && current == nil || status == .unknown) {
                SettingsActions {
                    Text(L10n.text("Could not verify the latest access or approvals."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    Button(L10n.text("Reload")) { reload() }
                }
            }
        }
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func areaName(_ area: Area, joined: Bool, status: CenterAreaStatus?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: area.icon.displaySymbol)
                .desktopUIFont(.title3).frame(width: 22).foregroundStyle(palette.areaIcon(area.tint).color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: area.name).desktopUIFont(.body, weight: .medium)
                if joined {
                    Text(verbatim: status?.label ?? (areas[area.id] == nil ? L10n.text("Checking access…") : CenterAreaStatus.unknown.label))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                if area.id == source {
                    Text(L10n.text("Selected Area")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
            }
        }.accessibilityElement(children: .combine)
    }

    @ViewBuilder private func actions(_ area: Area, joined: Bool, status: CenterAreaStatus?) -> some View {
        if manage {
            if joined {
                if target != nil, status != nil, status != .notAdded, status != .legacyRestriction {
                    let label = package.isRetiredInstallation ? L10n.text("Manage features") :
                        status == .unconfigured ? L10n.text("Continue setup") :
                        status == .resource || status == .missingStorage
                            ? L10n.text("Repair setup…") : L10n.text("Manage features")
                    Button(label) {
                        guard !busy, scope.matches(host: host, client: model.client) else { return }
                        configuring = area
                    }
                        .accessibilityLabel(L10n.text("\(label) in \(area.name)"))
                        .accessibilityIdentifier("center-configure-" + area.id.uuidString)
                }
                Button(role: .destructive) {
                    guard let client = areas[area.id], scope.matches(host: host, client: client),
                          let current = CenterAreaStatus.current(package, in: client), client.isMember(current) else {
                        failure = L10n.text("Reload before saving.")
                        reload()
                        return
                    }
                    let summary = AreaComponentRemoval.summary(item: current, area: area, hostName: model.hostName, client: client)
                    change = MembershipChange(area: area, scope: scope, summary: summary)
                } label: {
                    Text(verbatim: AreaComponentRemoval.label(area: area.name)).fixedSize(horizontal: false, vertical: true)
                }
                .disabled(status == nil || status == .notAdded)
                .accessibilityIdentifier("center-remove-" + area.id.uuidString)
            } else if target != nil {
                Button(L10n.text("Enable in Area")) {
                    guard scope.matches(host: host, client: model.client), !busy else { return }
                    configuring = area
                }
                .accessibilityLabel(L10n.text("Enable in \(area.name)"))
                .accessibilityIdentifier("center-add-" + area.id.uuidString)
            }
        }
    }

    @ViewBuilder private func destinations(_ client: ComponentClient, area: Area, status: CenterAreaStatus) -> some View {
        let pages = client.pages("view").filter { $0.text("installation") == package.fieldID }
        let widget = client.pages("widget").contains { $0.text("installation") == package.fieldID }
        if navigation != nil && (!pages.isEmpty || widget || status == .pending) {
            SettingsActions {
                ForEach(pages, id: \.fieldID) { page in
                    Button(L10n.text("Open \(client.entryTitle(page))")) {
                        guard canOpen(client), client.pages("view").contains(page) else { return }
                        navigation?.open(area.id, .component(page.fieldID))
                    }
                }
                if widget {
                    Button(L10n.text("Open Dashboard")) {
                        guard canOpen(client) else { return }
                        navigation?.open(area.id, .dashboard)
                    }
                }
                if status == .pending {
                    Button(L10n.text("Open Activity")) {
                        guard canOpen(client) else { return }
                        navigation?.open(area.id, .activity)
                    }
                }
            }.controlSize(.small).padding(.leading, 32)
        }
    }

    private func canOpen(_ client: ComponentClient) -> Bool {
        guard scope.matches(host: host, client: client), scope.matches(host: host, client: model.client),
              let current = CenterAreaStatus.current(package, in: client), current.canJoinArea,
              client.isMember(current), client.canUseComponents(for: current) else { return false }
        return true
    }

    private func clear() {
        for client in areas.values { client.invalidate() }
        areas = [:]
        activity = [:]
    }

    private func makeClient(_ id: UUID) -> ComponentClient {
        factory?.make(id) ?? ComponentClient(workspace: workspace, area: id)
    }

    private func readMembers(_ key: Key) async {
        clear()
        guard !key.members.isEmpty else { return }
        // Bindings are scoped to individual Areas. Request only members and
        // sequence reads so a large workspace cannot flood the paired session.
        for id in key.members {
            guard !Task.isCancelled, key.scope.matches(host: host, client: model.client) else { return }
            let client = makeClient(id)
            await client.refresh(force: true)
            guard !Task.isCancelled, key.scope.matches(host: host, client: model.client),
                  client.area == id, client.project == nil else { client.invalidate(); return }
            if key.scope.matches(host: host, client: client) {
                let result = try? await CenterAreaStatus.pending(client)
                guard !Task.isCancelled, key.scope.matches(host: host, client: model.client) else {
                    client.invalidate()
                    return
                }
                if key.scope.matches(host: host, client: client) { activity[id] = result }
            }
            areas[id] = client
        }
    }

    private func reload() {
        guard host == scope.session else { return }
        Task { await model.load(); serial = UUID() }
    }

    private func apply(_ request: MembershipChange) {
        guard !busy, !model.client.busy, !model.loading, !model.checking else { return }
        busy = true
        failure = nil
        Task {
            defer { busy = false }
            let expected = request.scope
            guard expected.matches(host: host, client: model.client) else { reload(); return }
            let client = makeClient(request.area.id)
            defer { client.invalidate() }
            await client.refresh(force: true)
            guard model.current?.installation?["id"] == expected.package["id"], model.tab == .manage,
                  expected.matches(host: host, client: client),
                  let row = CenterAreaStatus.current(expected.package, in: client),
                  request.summary == AreaComponentRemoval.summary(item: row, area: request.area,
                                                                  hostName: model.hostName, client: client),
                  workspace.state.areas.contains(where: { $0.id == request.area.id && $0.name == request.area.name }) else {
                failure = L10n.text("Access changed. Check the Area before continuing.")
                reload()
                return
            }
            do {
                try await expected.setMembership(false, area: request.area.id, host: host,
                                                 inventory: model.client, scoped: client)
            } catch {
                guard host == expected.session else { return }
                failure = L10n.text("Could not confirm the change. Check the refreshed Area before trying again.")
            }
            guard host == expected.session else { return }
            await model.load()
        }
    }
}
