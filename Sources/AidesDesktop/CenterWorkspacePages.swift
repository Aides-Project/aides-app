import AidesCore
import SwiftUI

/// Read-only workspace projections. Neither visiting this page nor expanding a
/// membership starts a scan, installs a version, or enables an Area.
struct CenterWorkspacePages: View {
    let width: CGFloat
    @Environment(CenterModel.self) private var model
    @Environment(\.desktopTypography) private var type
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        Group {
            if model.page == .sources {
                sources
            } else if !model.connected {
                CenterConnectionRecovery()
            } else if model.client.catalog == nil {
                if model.loading { ProgressView() }
                else { empty(L10n.text("Could not load installed components.")) }
            } else if model.page == .installed {
                installed
            } else if model.page == .updates {
                updates
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func empty(_ message: String, browse: Bool = false) -> some View {
        VStack(spacing: 14) {
            Image(systemName: browse ? "shippingbox" : "wifi.exclamationmark")
                .desktopUIFont(.largeTitle).foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
            Text(verbatim: message).desktopUIFont(.title3, weight: .semibold).multilineTextAlignment(.center)
            if browse {
                Button(L10n.text("Browse all components")) { model.navigate(.all) }.desktopLink()
            } else if model.connected { reload }
        }
        .padding(.vertical, 80).frame(maxWidth: .infinity)
    }

    private var reload: some View {
        Button(L10n.text("Reload", id: "centerDetail.reload")) { Task { await model.load(force: true) } }
            .buttonStyle(.desktopFlatProminent)
            .disabled(!model.connected || model.loading || model.media.loading || model.checking || model.client.busy)
            .accessibilityIdentifier("component-center-reload")
    }

    @ViewBuilder private var installed: some View {
        let items = model.installed
        if items.isEmpty {
            empty(L10n.text("No components installed"), browse: true)
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !model.workspace.isLocalMode {
                    Label(model.hostName, systemImage: model.workspace.serverDeviceSymbol)
                        .desktopUIFont(.body).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 3).padding(.bottom, 12)
                }
                ForEach(items) { item in
                    CenterInstalledRow(item: item, width: width, first: item.id == items.first?.id)
                }
            }
        }
    }

    private var updates: some View {
        let official = model.installed.filter { $0.installation?.acceptsOfficialUpdates == true }
        let pending = model.updates
        let outcomes = official.filter { !$0.needsUpdate && resultText($0) != nil }
        return LazyVStack(alignment: .leading, spacing: 0) {
            banner(official, count: pending.count)
                .padding(.top, 5).padding(.bottom, 16)
            ForEach(pending) { item in
                CenterUpdateRow(item: item, width: width)
            }
            ForEach(outcomes) { item in
                CenterRow(item: item, width: width, first: item.id == outcomes.first?.id,
                          subtitle: resultText(item), small: width <= 600)
            }
            if official.isEmpty {
                Button(L10n.text("Browse all components")) { model.navigate(.all) }.desktopLink()
            }
        }
    }

    private func resultText(_ item: CenterItem) -> String? {
        if item.status == "repair" { return L10n.text("Needs repair") }
        if !model.readOnly {
            if item.status == "incompatible" { return L10n.text("Incompatible") }
            if item.status == "blocked" { return L10n.text("Update blocked") }
            if item.entry == nil { return L10n.text("No matching catalog entry") }
        }
        guard let row = item.update, row.text("status") != "current" else { return nil }
        if ["available", "review"].contains(row.text("status")) {
            return L10n.text("Previous result") + "\n" + row.updateDescription
        }
        return row.updateDescription
    }

    private func banner(_ official: [CenterItem], count: Int) -> some View {
        let supported = model.client.catalog?.flag("backgroundUpdates") == true
        let stacked = width < type.uiSize * 31
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                             : AnyLayout(HStackLayout(spacing: 15))
        let status = CenterCheckSummary(installations: official.compactMap(\.installation),
                                        rows: official.compactMap(\.update), pending: count,
                                        supported: supported, checkedAt: model.checkedAt,
                                        failure: model.checkFailure, checking: model.checking,
                                        verified: !model.readOnly && official.allSatisfy { $0.status == "installed" })
        return layout {
            HStack(spacing: 15) {
                Image(systemName: status.symbol).desktopUIFont(.title2).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: status.title).desktopUIFont(.body, weight: .medium, monospacedDigit: true)
                        .accessibilityAddTraits(.isHeader)
                    if !status.detail.isEmpty {
                        Text(verbatim: status.detail).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    }
                    if let time = status.timeLabel {
                        Text(verbatim: time).desktopUIFont(.callout, monospacedDigit: true)
                            .foregroundStyle(DesktopSecondary())
                    }
                    if supported && official.contains(where: { $0.installation?.componentUpdatePolicy == "auto" }) {
                        ComponentUpdateNotice(hostName: model.hostName)
                    } else if !model.workspace.isLocalMode && !official.isEmpty {
                        Label(model.hostName, systemImage: model.workspace.serverDeviceSymbol)
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if supported && !official.isEmpty {
                Button(status.retry ? L10n.text("Try again") : L10n.text("Check for Updates")) {
                    Task { await model.checkUpdates() }
                }
                .buttonStyle(.desktopFlat).fixedSize()
                .disabled(model.checking || model.loading || model.client.busy || !model.connected)
                .help(L10n.text("Checks all eligible official components, including manual updates."))
                .accessibilityIdentifier("component-center-check-updates")
            }
        }
        .padding(19).frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.sidebar.color, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.connected {
                CenterSourceSummary(width: width, reload: reload)
            } else {
                CenterConnectionRecovery()
            }
        }
        .padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Keep verification of the install source independent of presentation data.
/// A website refresh can fail while matched cached or bundled copy is still visible.
struct CenterSourceStatus {
    let label: String
    var checkedAt: String?
    var warning: String?

    static func catalog(_ catalog: ComponentJSON?, loading: Bool, readOnly: Bool, now: Date) -> Self {
        if loading { return .init(label: L10n.text("Checking…")) }
        guard let catalog else {
            return .init(label: L10n.text("Unavailable"),
                         warning: L10n.text("Check the host’s network and reload before installing or updating."))
        }
        let stamp = catalog.text("checkedAt")
        if let expiry = catalog["expiresAt"],
           ((try? Date(expiry.stringValue ?? "", strategy: .iso8601)) ?? .distantPast) <= now {
            return .init(label: L10n.text("Verification expired"), checkedAt: stamp,
                         warning: L10n.text("Reload to verify the catalog again."))
        }
        if catalog.flag("cached") {
            return .init(label: L10n.text("Read-only cache"), checkedAt: stamp,
                         warning: L10n.text("The host couldn’t verify a new catalog. Reload before installing or updating."))
        }
        if readOnly {
            return .init(label: L10n.text("Read only"), checkedAt: stamp,
                         warning: L10n.text("Update the App Server to install components.", id: "centerWorkspacePages.updateTheAppServerToInstallComponents"))
        }
        return .init(label: L10n.text("Verified", id: "centerWorkspacePages.verified"), checkedAt: stamp)
    }

    static func website(supported: Bool, loading: Bool, failed: Bool, cached: Bool,
                        checkedAt: String, matches: Int?, total: Int) -> Self {
        guard supported else { return .init(label: L10n.text("Not supported by this host")) }
        if loading { return .init(label: L10n.text("Loading…")) }
        guard let matches, matches > 0 || total == 0 else {
            return .init(label: L10n.text("Using catalog descriptions"),
                         warning: L10n.text("Website content unavailable. Try reloading later."))
        }
        let bundled = checkedAt.isEmpty && cached
        let fallback = bundled ? L10n.text("Built-in copy") : L10n.text("Cached")
        var result = Self(label: cached || failed ? fallback : L10n.text("Loaded", id: "centerWorkspacePages.loaded"),
                          checkedAt: bundled ? nil : checkedAt)
        if failed {
            result.warning = L10n.text("Refresh failed. Try reloading later.")
        } else if matches < total {
            result.warning = L10n.text("Some components use catalog descriptions.")
        }
        return result
    }

    static func installations(_ catalog: ComponentJSON?, loading: Bool) -> Self {
        guard let count = catalog?["installations"]?.arrayValue?.count else {
            if loading { return .init(label: L10n.text("Loading…")) }
            return .init(label: L10n.text("Unknown", id: "centerWorkspacePages.unknown"),
                         warning: L10n.text("Reload to check installed components."))
        }
        return .init(label: L10n.plural("centerWorkspacePages.componentsInstalled", count: count))
    }

    var timeLabel: String? {
        guard let checkedAt else { return nil }
        guard let date = try? Date(checkedAt, strategy: .iso8601) else {
            return L10n.text("Last success unknown")
        }
        let style = Date.FormatStyle().month().day().hour().minute().locale(L10n.locale)
        let dateText = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
            ? date.formatted(style) : date.formatted(style.year())
        return L10n.text("Last success ") + dateText
    }
}

private struct CenterSourceSummary<Reload: View>: View {
    let width: CGFloat
    let reload: Reload
    @Environment(CenterModel.self) private var model
    @Environment(CenterMedia.self) private var media
    @Environment(\.desktopTypography) private var type
    @Environment(\.desktopPalette) private var palette

    private var local: Bool { model.workspace.isLocalMode }
    private var thisMac: String { model.workspace.isPreview ? "Mac" : model.workspace.deviceName }
    private var stacked: Bool { width < type.uiSize * 28 }

    var body: some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                             : AnyLayout(HStackLayout(spacing: 16))
        layout {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: local ? thisMac : model.hostName)
                    .desktopUIFont(.title3, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Label(local ? L10n.text("Connected to this Mac") : L10n.text("Connected to remote host"),
                      systemImage: "checkmark.circle")
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                Text(L10n.text("The host installs and updates components for the whole workspace. Access is set per Area."))
                    .desktopUIFont(.body)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            reload.fixedSize()
        }
        Divider().overlay(palette.edge.color)
        let expiry = try? Date(model.catalog?.text("expiresAt") ?? "", strategy: .iso8601)
        TimelineView(.explicit([Date.distantPast] + (expiry.map { [$0] } ?? []))) { _ in
            sourceRow(L10n.text("Signed catalog"),
                      .catalog(model.catalog, loading: model.loading, readOnly: model.readOnly, now: Date()))
        }
        if let catalog = model.catalog {
            Divider().overlay(palette.edge.color)
            sourceRow(L10n.text("Website content"),
                      .website(supported: catalog["centerVersion"]?.intValue == 1,
                               loading: media.loading || model.loading, failed: media.failed,
                               cached: media.cached, checkedAt: media.checkedAt,
                               matches: media.index?.items("entries").count, total: catalog.items("entries").count))
        }
        Divider().overlay(palette.edge.color)
        sourceRow(L10n.text("Workspace records"),
                  .installations(model.client.catalog, loading: model.loading))
        Divider().overlay(palette.edge.color)
        DisclosureGroup(L10n.text("Source details")) {
            details
        }
        .desktopUIFont(.body)
        .accessibilityIdentifier("component-center-source-details")
    }

    private func sourceRow(_ title: String, _ status: CenterSourceStatus) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                             : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 16))
        return layout {
            Text(verbatim: title).desktopUIFont(.body, weight: .medium)
                .frame(width: stacked ? nil : width * 0.25, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                if status.checkedAt != nil {
                    Text(verbatim: status.label)
                        .desktopUIFont(.callout, weight: .medium)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .foregroundStyle(palette.hover.foreground)
                        .background(palette.hover.background, in: RoundedRectangle(cornerRadius: 5))
                } else {
                    Text(verbatim: status.label).desktopUIFont(.body, monospacedDigit: true)
                }
                if let hint = status.warning {
                    Label(hint, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
                }
                if let time = status.timeLabel {
                    Text(verbatim: time).desktopUIFont(.callout, monospacedDigit: true)
                        .foregroundStyle(DesktopSecondary())
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func fact(_ title: String, _ value: String) -> some View {
        CenterDetailFact(label: title, value: value, width: max(1, width - 20))
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !local {
                fact(L10n.text("This Mac", id: "centerWorkspacePages.thisMac"), thisMac)
                fact(L10n.text("Host address"), model.workspace.address)
            }
            if let id = model.client.catalog?["workspaceID"]?.stringValue {
                fact(L10n.text("Workspace ID", id: "centerWorkspacePages.workspaceId"), id)
            }
            if let revision = model.catalog?["catalogRevision"]?.intValue {
                fact(L10n.text("Catalog revision"), String(revision))
            }
            if let stamp = model.catalog?["checkedAt"]?.stringValue, !stamp.isEmpty {
                fact(L10n.text("Catalog verified"), stamp)
            }
            if let stamp = model.catalog?["expiresAt"]?.stringValue, !stamp.isEmpty {
                fact(L10n.text("Catalog expires"), stamp)
            }
            if media.index != nil && !media.checkedAt.isEmpty {
                fact(L10n.text("Website checked"), media.checkedAt)
            }
            if let error = model.failure ?? model.catalog?["reason"]?.stringValue, !error.isEmpty {
                fact(L10n.text("Catalog issue"), L10n.error(error))
            }
            fact(L10n.text("Verification"),
                 L10n.text("The host verifies component identities, versions, compatibility, permissions and packages."))
            fact(L10n.text("Website"),
                 L10n.text("Descriptions, examples and changes come from each release and its translations."))
            fact(L10n.text("Workspace"),
                 L10n.text("The workspace provides installed versions, pending updates, Area membership and access."))
        }
    }
}

private struct CenterInstalledRow: View {
    let item: CenterItem
    let width: CGFloat
    let first: Bool
    @Environment(CenterModel.self) private var model
    @ViewState private var expanded = false

    private var membershipKnown: Bool {
        model.client.supportsMembership && item.installation?["memberAreas"]?.arrayValue != nil
    }

    private var areas: [Area] {
        guard membershipKnown, let package = item.installation else { return [] }
        let members = Set(package.strings("memberAreas"))
        return model.workspace.state.areas.filter { members.contains($0.id.uuidString) }
    }

    private var subtitle: String {
        guard let package = item.installation else { return "" }
        var labels = [String]()
        let version = package["manifest"]?.text("version") ?? ""
        if !version.isEmpty { labels.append(version) }
        if !package.isOfficial { labels.append(package.text("source") == "github" ? "GitHub" : L10n.text("Local")) }
        if package.flag("invalid") { labels.append(L10n.text("Needs repair")) }
        if package.flag("incompatible") { labels.append(L10n.text("Incompatible")) }
        if item.requiresUpdateReview { labels.append(L10n.text("Review required", id: "centerWorkspacePages.reviewRequired")) }
        else if item.needsUpdate { labels.append(L10n.text("Update available", id: "centerWorkspacePages.updateAvailable")) }
        if !membershipKnown {
            labels.append(L10n.text("Area membership unknown"))
        } else if package.items("memberAreas").isEmpty {
            labels.append(L10n.text("Not in an Area"))
        } else {
            var names = areas.map(\.name)
            if !expanded, !model.client.componentsAlwaysOn, !package.items("pausedMemberAreas").isEmpty {
                labels.append(ComponentClient.hostUpdateHint)
            }
            if names.count < package.items("memberAreas").count { names.append(L10n.text("Unknown Area")) }
            if !expanded || areas.isEmpty {
                labels.append(L10n.text("Added to ") + names.joined(separator: L10n.text(", ", id: "list.separator")))
            } else if names.count > areas.count {
                labels.append(L10n.text("Unknown Area"))
            }
        }
        return labels.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CenterRow(item: item, width: width, first: first, subtitle: subtitle,
                      small: width <= 600, expansion: areas.isEmpty ? nil : $expanded, installedList: true)
            if expanded, let package = item.installation {
                ForEach(areas) { area in
                    CenterMembershipFact(package: package, area: area, width: width)
                }
                .padding(.bottom, 8)
            }
        }
    }
}

private struct CenterMembershipFact: View {
    let package: ComponentJSON
    let area: Area
    let width: CGFloat
    @Environment(CenterModel.self) private var model
    @Environment(\.centerAreaClient) private var factory
    @ViewState private var client: ComponentClient?
    @ViewState private var pending: [ComponentJSON]?

    private var scope: CenterManagementScope? {
        CenterManagementScope(package, host: .current(model.workspace), client: model.client)
    }

    private var status: String {
        guard let client, model.connected, client.area == area.id,
              scope?.matches(host: .current(model.workspace), client: client) == true else {
            return CenterAreaStatus.unknown.label
        }
        return CenterAreaStatus.verified(package, client: client, pending: pending).label
    }

    var body: some View {
        let inset: CGFloat = width > 450 ? 56 : 0
        CenterDetailFact(label: area.name, value: status, width: width - inset)
            .padding(.leading, inset)
            .task(id: scope) {
                client?.invalidate()
                pending = nil
                guard let scope else { return }
                let areaClient = factory?.make(area.id) ?? ComponentClient(workspace: model.workspace, area: area.id)
                client = areaClient
                await areaClient.refresh()
                guard !Task.isCancelled, areaClient.area == area.id,
                      scope.matches(host: .current(model.workspace), client: areaClient) else { return }
                let rows = try? await CenterAreaStatus.pending(areaClient)
                guard !Task.isCancelled, client === areaClient else { return }
                pending = rows
            }
            .onDisappear { client?.invalidate() }
    }
}
