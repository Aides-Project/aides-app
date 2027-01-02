import AidesCore
import SwiftUI

/// Resolve the next action from this Area's current projection. A hidden
/// widget, a disabled feature and a grant awaiting repair are distinct.
@MainActor
enum DashboardEmptyState: Equatable {
    case install, join, legacyRestriction, hidden, layoutUnavailable, setup, unavailable, unverified, noWidgets
    case disabled(String?), review(String?), open(String, String)

    static func resolve(_ client: ComponentClient) -> Self {
        if client.supportsMembership {
            guard client.catalog?["areaEnabled"]?.boolValue != nil,
                  client.catalog?["bindings"]?.arrayValue != nil,
                  client.installations.allSatisfy({ package in
                      guard package.canJoinArea else { return true }
                      let keys = client.hasLegacyPauseProjection ? ["memberAreas", "pausedComponentAreas"] : ["memberAreas"]
                      return keys.allSatisfy { key in
                          package[key]?.arrayValue?.allSatisfy { UUID(uuidString: $0.stringValue ?? "") != nil } == true
                      }
                  }) else { return .unverified }
        }
        guard client.areaEnabled else { return .legacyRestriction }
        guard !client.installations.isEmpty else { return .install }
        let members = client.members
        guard !members.isEmpty else {
            return client.installations.contains(where: { $0.canJoinArea }) ? .join : .unavailable
        }
        let active = members.filter { $0.canJoinArea && client.canUseComponents(for: $0) }
        guard !active.isEmpty else {
            return members.contains(where: { client.isPaused($0) }) ? .legacyRestriction : .unavailable
        }
        if !client.displayPages("widget").isEmpty {
            return client.widgetRevision == nil ? .layoutUnavailable : .hidden
        }
        let ids = Set(active.map(\.fieldID))
        let widgets = client.bindings.filter {
            $0.text("kind") == "widget" && $0.items("projects").isEmpty && ids.contains($0.text("installation"))
        }
        let broken = Set(widgets.filter { $0.flag("configuredEnabled") || $0.flag("enabled") }.map { $0.text("installation") })
        if !broken.isEmpty { return .review(broken.count == 1 ? broken.first : nil) }
        let disabled = Set(widgets.filter { $0["configuredEnabled"] == .bool(false) }.map { $0.text("installation") })
        if !disabled.isEmpty { return .disabled(disabled.count == 1 ? disabled.first : nil) }
        if active.allSatisfy({ $0["manifest"]?.objectValue != nil }),
           active.allSatisfy({ $0["manifest"]?.items("widgets").isEmpty == true }) { return .noWidgets }
        let pages = Set(client.pages("view").map(\.fieldID))
        if let page = client.destinations().first(where: { pages.contains($0.id) }) {
            return .open(page.id, page.name)
        }
        return .setup
    }
}

/// Unlike the previous layout draft, browsing does not require an instance,
/// a layout revision, or write access. An ordinary catalog refresh can leave
/// the current snapshot temporarily nil while keeping the same client.
@MainActor
struct DashboardGalleryTarget: Identifiable {
    let id = UUID()
    private let areaID: UUID
    private let workspaceID: UUID?
    private weak var owner: ComponentClient?

    init?(client: ComponentClient, area: UUID, workspace: UUID?) {
        guard client.area == area, client.project == nil else { return nil }
        areaID = area
        workspaceID = workspace ?? client.catalog?["workspaceID"]?.stringValue.flatMap(UUID.init(uuidString:))
        owner = client
        guard matches(client: client, area: area, workspace: workspace) else { return nil }
    }

    func matches(client: ComponentClient, area: UUID, workspace: UUID?) -> Bool {
        guard owner === client, areaID == area, client.area == area, client.project == nil else { return false }
        if let workspaceID, let workspace, workspaceID != workspace { return false }
        if let value = client.catalog?["workspaceID"] {
            guard let id = value.stringValue.flatMap(UUID.init(uuidString:)) else { return false }
            return workspaceID == id
        }
        return true
    }
}

struct AreaDashboard: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accountNavigation) private var accountNavigation
    @ViewState private var viewport: WidgetGridGeometry?
    let workspace: Workspace
    let area: Area
    let session: AreaSession
    let selection: WorkspacePage?
    let show: (WorkspacePage) -> Void
    let openSettings: () -> Void
    var managePage: ((AreaDestination) -> Void)? = nil
    @ViewState private var stripeFocus = StripeTileFocus()
    @ViewState private var analyticsFocus = AnalyticsTileFocus()
    @ViewState private var xeroFocus = XeroTileFocus()
    @ViewState private var miroFocus = MiroWidgetFocus()
    @ViewState private var projectFocus = ProjectWidgetFocus()
    @ViewState private var shopFocus = ShopTileFocus()
    @ViewState private var hubSpotFocus = HubSpotTileFocus()
    @ViewState private var daySelection: WidgetDaySelection?
    @ViewState private var editor: DashboardGalleryTarget?
    @ViewState private var setup: Setup?
    private struct Setup: Identifiable {
        let id = UUID()
        let installation: String?
        var generation: String?
    }

    private func configure(_ installation: String?) {
        guard let installation else { setup = Setup(installation: nil); return }
        guard let item = client.members.first(where: { $0.fieldID == installation }) else { return }
        setup = Setup(installation: item.fieldID, generation: item.text("generation"))
    }

    private var client: ComponentClient { session.client }

    private var online: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition
    }

    private var destination: AreaDestination? {
        guard case let .component(id) = selection else { return nil }
        return client.destinations().first { $0.id == id }
    }

    private var sectionName: String {
        if case .component = selection { return destination?.name ?? L10n.text("Components") }
        return L10n.text("Dashboard")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let message = client.message {
                WorkspacePageLayout(sectionName) {
                    Button(L10n.text("Reload")) { Task { await client.refresh(force: true) } }
                        .buttonStyle(.desktopFlat)
                } content: {
                    ComponentPageScroll {
                        Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(DesktopSecondary())
                    }
                }
            } else if client.revision == nil && !workspace.isPreview {
                WorkspacePageLayout(sectionName) { EmptyView() } content: {
                    ProgressView().controlSize(.small).padding(20)
                }
            } else if case let .component(id) = selection {
                component(id).id(id)
            } else {
                dashboard
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("area-dashboard")
        .environment(\.stripeTileFocus,stripeFocus)
        .environment(\.analyticsTileFocus,analyticsFocus)
        .environment(\.xeroTileFocus,xeroFocus)
        .environment(\.miroFocus,miroFocus)
        .environment(\.projectWidgetFocus,projectFocus)
        .environment(\.shopTileFocus,shopFocus)
        .environment(\.hubSpotTileFocus,hubSpotFocus)
        .onChange(of:selection) {
            stripeFocus.keepOnly(selection)
            analyticsFocus.keepOnly(selection)
            xeroFocus.keepOnly(selection)
            projectFocus.keepOnly(selection)
            shopFocus.keepOnly(selection)
            hubSpotFocus.keepOnly(selection)
            if let daySelection, selection != .component(daySelection.view.fieldID) { self.daySelection = nil }
        }
        .onChange(of:client.epoch) {
            daySelection = nil
            stripeFocus.keepOnly(nil)
            analyticsFocus.keepOnly(nil)
            projectFocus.keepOnly(nil)
            shopFocus.keepOnly(nil)
            hubSpotFocus.keepOnly(nil)
        }
        .managementFocusRestore(coveredBy: editor != nil || setup != nil)
        .onChange(of:client.epoch) { xeroFocus.keepOnly(nil) }
        .onChange(of: workspace.workspaceResetRevision) { editor = nil; setup = nil }
        .onChange(of: editor.map(galleryIsCurrent)) { _, valid in
            if valid == false { editor = nil }
        }
        .sheet(item: $editor) { target in
            if galleryIsCurrent(target) {
                WidgetGallery(workspace: workspace, area: area, client: client, initialInstallationID: nil)
            }
        }
        .sheet(item: $setup, onDismiss: {
            Task { await client.refresh() }
        }) { target in
            ContextSettingsSheet(workspace: workspace, area: area.id, installationID: target.installation,
                                 generation: target.generation, initialComponents: true)
        }
    }

    @ViewBuilder private func component(_ id: String) -> some View {
        if let target = destination, let page = client.displayPages("view").first(where: { $0.fieldID == id }),
           let issue = client.accountIssue(for: page) {
            WorkspacePageLayout(target.name) { EmptyView() } content: {
                ComponentPageScroll {
                    VStack(alignment: .leading, spacing: 16) {
                        AccountAccessNotice(workspace: workspace, issue: issue)
                        BotChannelRecovery(client: client, binding: page, online: online, unavailableAccount: true)
                    }
                }
            }
            ComponentPageFooter { management(target) }
        } else if let target = destination, let selected = client.pages("view").first(where: { $0.fieldID == id }) {
            ScrollViewReader { proxy in
                selectedPage(selected, target: target, scroll: proxy)
            }
            .environment(\.componentPagePlacement, .workspace)
        } else {
            WorkspacePageLayout(sectionName) { EmptyView() } content: {
                ComponentPageScroll {
                    Text(L10n.text("Review required")).foregroundStyle(DesktopSecondary())
                }
            }
        }
    }

    @ViewBuilder private func selectedPage(_ selected: ComponentJSON, target: AreaDestination,
                                           scroll: ScrollViewProxy) -> some View {
        let configure = {
            guard target.matches(client, in: area.id), client.pages("view").contains(selected) else { return }
            self.configure(selected.text("installation"))
        }
        let open: (String) -> Void = { id in
            guard online, target.matches(client, in: area.id), client.pages("view").contains(selected),
                  client.pages("view").contains(where: { $0.fieldID == id }) else { return }
            show(.component(id))
        }
        if let files = client.filesPage(selected) {
            FileLocationsPanel(workspace: workspace, client: client, binding: selected, page: files,
                               showSource: open) {
                panel(selected, scroll: scroll)
            } management: {
                management(target)
            }.id(client.epoch)
        } else if client.botPackage(for: selected) != nil || client.rssConnector(for: selected) != nil {
            // These two panels hold the live state (approval and feed revision)
            // required to enable their source controls. They own the whole footer.
            panel(selected, scroll: scroll, sources: ComponentPageSourceActions(open: open, manage: management(target)))
        } else {
            let accounts = client.inboxAccounts(for: selected)
            if accounts.isEmpty {
                panel(selected, scroll: scroll)
                ComponentPageFooter {
                    if online {
                        HealthReview(workspace: workspace, client: client, selected: selected)
                        AnalyticsComparison(client: client, selected: selected)
                        AgendaPicker(client: client, selected: selected, configure: configure, open: open)
                    }
                    management(target)
                }.id(client.epoch)
            } else if online {
                InboxGroup(title: client.entryTitle(selected), accounts: accounts) { account in
                    panel(account.binding, inbox: account, scroll: scroll)
                } management: {
                    management(target)
                }.id(client.epoch)
            } else {
                WorkspacePageLayout(target.name) { EmptyView() } content: {
                    ComponentPageScroll { Text(L10n.text("Offline")).foregroundStyle(DesktopSecondary()) }
                }
            }
        }
    }

    private func management(_ target: AreaDestination) -> WorkspaceManageFeaturesButton? {
        guard let installation = target.installation, target.matches(client, in: area.id) else { return nil }
        return WorkspaceManageFeaturesButton(page: target) { current in
            guard selection == .component(current.id), current.matches(client, in: area.id),
                  current.installation == installation else { return }
            if let managePage { managePage(current) }
            else { configure(installation.id) }
        }
    }

    private func galleryIsCurrent(_ target: DashboardGalleryTarget) -> Bool {
        target.matches(client: client, area: area.id, workspace: workspace.currentWorkspaceID)
            && workspace.state.areas.contains { $0.id == area.id }
    }

    private var editWidgets: some View {
        Button {
            guard let target = DashboardGalleryTarget(client: client, area: area.id, workspace: workspace.currentWorkspaceID),
                  galleryIsCurrent(target) else { return }
            editor = target
        } label: {
            Label(L10n.text("Edit widgets"), systemImage: "slider.horizontal.3")
        }
        .accessibilityIdentifier("edit-dashboard")
    }

    private var dashboard: some View {
        let layout = client.widgetLayout
        let grid = layout.grid
        let hasWidgets = (grid?.rows ?? 0) > 0
        let restricted = client.members.contains { client.isPaused($0) }
        return WorkspacePageLayout(L10n.text("Dashboard"), id: "dashboard-header") {
            if hasWidgets { editWidgets.buttonStyle(.desktopFlat) }
        } content: {
            dashboardBody(layout, grid: grid, hasWidgets: hasWidgets, restricted: restricted)
                // Keep the grid's ten-column measurement and drag targets independent of the header.
                .padding(.horizontal, 24)
                .padding(.top, 14)
                .padding(.bottom, 18)
        }
    }

    private func dashboardBody(_ layout: WidgetLayoutQueue, grid: WidgetGrid?, hasWidgets: Bool,
                               restricted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            if let message = layout.message {
                Text(verbatim: message).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let grid, hasWidgets {
                if restricted { hostNotice }
                if let viewport, viewport.columns == grid.columns {
                    let cards = DashboardGridCards(client)
                    WidgetGridViewport(layout: layout, grid: grid, geometry: viewport,
                                       title: { cards.title($0) }, canMove: { cards.canMove($0) }) { item in
                        widget(item, cards: cards)
                    }
                }
            } else {
                let state = DashboardEmptyState.resolve(client)
                if restricted && state != .legacyRestriction && state != .unverified { hostNotice }
                emptyState(state)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Measure even an empty dashboard, so the first placement uses the
        // actual column count. Resizing never enqueues a layout transaction.
        .onGeometryChange(for: WidgetGridGeometry.self) { [displayScale] proxy in
            WidgetGridGeometry(width: proxy.size.width, scale: displayScale)
        } action: { geometry in
            viewport = geometry
            layout.setColumns(geometry.columns)
        }
        // A different Area can occupy the very same frame. Give each lease
        // its own initial measurement and discard the previous drag state.
        .id(ObjectIdentifier(layout))
    }

    @ViewBuilder private func widget(_ item: WidgetGridItem, cards: DashboardGridCards) -> some View {
        let title = cards.title(item.id)
        switch cards.content(item.id) {
        case .placing:
            WidgetFace(model: .init(title: title, size: item.size, state: .loading,
                                    message: L10n.text("Adding widget…")))
        case .unavailable:
            WidgetFace(model: .init(title: title, size: item.size, state: .denied))
        case .repair(let binding):
            repair(binding, title: title, item: item)
        case .live(let binding):
            let itemCopy = widgetCopy(binding)
            BoundComponentPanel(workspace: workspace, client: client, item: binding, inbox: nil,
                                scroll: nil, daySelection: $daySelection, show: show, widgetTitle: title)
                .environment(\.dashboardWidgetSize, item.size)
                .environment(\.dashboardWidgetTitle, title)
                .environment(\.dashboardWidgetPresentation, cards.presentation(binding))
                .environment(\.layoutDirection, itemCopy.direction)
        }
    }

    private func widgetCopy(_ binding: ComponentJSON) -> ComponentCopy {
        let package = client.installations.first { $0.fieldID == binding.text("installation") }
        return ComponentCopy(tables: package?["locales"]?.objectValue ?? [:], preferences: client.componentPreferences)
    }

    @ViewBuilder private func repair(_ binding: ComponentJSON, title: String, item: WidgetGridItem) -> some View {
        let size = item.size
        if let issue = client.accountIssue(for: binding), let accountNavigation,
           workspace.currentWorkspaceID == issue.workspace {
            Button {
                guard client.accountIssue(for: binding) == issue, workspace.currentWorkspaceID == issue.workspace,
                      workspace.isConnected, !workspace.hasPendingTransition else { return }
                accountNavigation.open(issue.workspace, issue.connection)
            } label: {
                WidgetFace(model: .init(title: title, size: size, state: .setup,
                                        message: issue.reason + "\n" + issue.displayLabel))
            }
            .buttonStyle(.plain)
            .help(L10n.text("Manage connection…"))
            .accessibilityHint(L10n.text("Manage connection…"))
            .accessibilityIdentifier("manage-unavailable-connection")
        } else {
            WidgetFace(model: .init(title: title, size: size, state: .setup))
        }
    }

    private var hostNotice: some View {
        SettingsActions {
            Text(verbatim: ComponentClient.hostUpdateHint)
                .foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
            Button(L10n.text("Reload")) { Task { await client.refresh(force: true) } }
                .buttonStyle(.desktopFlat)
        }
    }

    private func emptyState(_ state: DashboardEmptyState) -> some View {
        VStack(spacing: 12) {
            switch state {
            case .legacyRestriction:
                hostNotice
            case .install:
                Text(L10n.text("Install components to add widgets."))
            case .join:
                Text(L10n.text("No components have been added to this Area."))
            case .hidden:
                Text(L10n.text("All widgets are hidden."))
            case .layoutUnavailable:
                Text(L10n.text("The workspace host did not provide an editable dashboard layout."))
            case .unverified:
                Text(L10n.text("Could not verify widget settings for this Area."))
                Button(L10n.text("Reload")) { Task { await client.refresh(force: true) } }
            case .review:
                Text(L10n.text("Check widget sources and access in this Area."))
            case .disabled:
                Text(L10n.text("Widgets are turned off in this Area."))
            case .noWidgets:
                Text(L10n.text("The components in this Area have no widgets."))
            case .unavailable:
                Text(L10n.text("Check this package in Components → Installed."))
            case .setup, .open:
                Text(L10n.text("No widgets have been set up in this Area."))
            }
            if state != .unverified { editWidgets }
        }
        .desktopUIFont(.body)
        .buttonStyle(.desktopFlatProminent)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func panel(_ item: ComponentJSON, inbox: InboxAccount? = nil, scroll: ScrollViewProxy? = nil,
                                    sources: ComponentPageSourceActions? = nil) -> some View {
        BoundComponentPanel(workspace: workspace, client: client, item: item, inbox: inbox,
                            scroll: scroll, daySelection: $daySelection, show: show, sourceActions: sources)
    }
}

private extension MailWidget {
    static var setupHint: String {
        L10n.text("Check the mail account, message list and background refresh access. Enable its scheduled refresh in Automations.")
    }
}

/// The dashboard and a user-opened chat destination share the same native
/// panels and checks. A chat result never supplies their page data or actions.
struct BoundComponentPanel: View {
    @Environment(\.miroFocus) private var miroFocus
    let workspace: Workspace
    let client: ComponentClient
    let item: ComponentJSON
    let inbox: InboxAccount?
    let scroll: ScrollViewProxy?
    @Binding var daySelection: WidgetDaySelection?
    let show: (WorkspacePage) -> Void
    var widgetTitle: String? = nil
    var sourceActions: ComponentPageSourceActions? = nil

    private func route(_ target: String) -> ComponentNavigationRoute {
        .resolve(target, from: item, client: client, online: workspace.isConnected &&
            workspace.connectionError == nil && !workspace.hasPendingTransition)
    }

    var body: some View {
        let title = widgetTitle ?? client.destinations(item.text("kind")).first { $0.id == item.fieldID }?.name ?? item.fieldName
        let navigate: (String) -> Bool = { target in
            guard let id = client.pageDestination(target, from:item) else { return false }
            miroFocus?.stage(item,target:id,client:client,device:workspace.deviceID)
            show(.component(id))
            return true
        }
        if AnalyticsTileFocus.applies(item,client:client) {
            ExternalReportWidget(workspace: workspace, client: client, binding: item, title: title,
                                 target: item.text("entry"), navigate: navigate)
                .id(client.displayEpoch(item).uuidString + item.fieldID + String(workspace.connectionRevision))
        } else if let issue = client.accountIssue(for:item) {
            VStack(alignment:.leading,spacing:10) {
                Text(verbatim:title).desktopUIFont(.title3,weight:.semibold)
                AccountAccessNotice(workspace:workspace,issue:issue)
                BotChannelRecovery(client: client, binding: item,
                    online: workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition,
                    unavailableAccount: true)
            }
        } else if AnalyticsNativePanel.applies(item,client:client) {
            AnalyticsNativePanel(workspace:workspace,client:client,binding:item,title:title)
                .id(client.displayEpoch(item).uuidString + item.fieldID + String(workspace.connectionRevision))
        } else if client.noteSource(for: item) != nil {
            ComponentNotesPanel(workspace: workspace, client: client, binding: item, alias: title)
                .environment(\.selectionSource, item)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if SentryNativePanel.applies(item,client:client) {
            SentryNativePanel(workspace:workspace,client:client,binding:item,title:title)
                .id(client.displayEpoch(item).uuidString + item.fieldID + String(workspace.connectionRevision))
        } else if SentryTileFocus.applies(item,client:client) {
            ExternalReportWidget(workspace: workspace, client: client, binding: item, title: title,
                                 target: "sentry", navigate: navigate)
                .id(client.displayEpoch(item).uuidString + item.fieldID + String(workspace.connectionRevision))
        } else if client.miroView(item) {
            MiroPanel(workspace:workspace,client:client,binding:item,title:title,focus:miroFocus)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if client.mapConnector(for: item) != nil {
            ComponentMapPanel(workspace:workspace,client:client,binding:item,title:title)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if client.contactSource(for: item) != nil {
            ComponentContactsPanel(workspace: workspace, client: client, binding: item, alias: title)
        } else if client.usesApplePhotos(item) {
            ComponentPhotosPanel(workspace: workspace, client: client, binding: item, alias: title, scroll: scroll)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if client.usesAppleWeather(item) {
            ComponentWeatherPanel(workspace:workspace, client:client, binding:item, alias:title, navigate:navigate)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if StripeTileFocus.applies(item,client:client) {
            ExternalReportWidget(workspace: workspace, client: client, binding: item, title: title,
                                 target: "stripe", navigate: navigate)
                .id(client.displayEpoch(item).uuidString + item.fieldID + String(workspace.connectionRevision))
        } else if XeroTileFocus.applies(item,client:client) {
            ExternalReportWidget(workspace: workspace, client: client, binding: item, title: title,
                                 target: "xero", navigate: navigate)
                .id(client.displayEpoch(item).uuidString + item.fieldID + String(workspace.connectionRevision))
        } else if client.usesLogs(item) {
            ComponentLogPanel(workspace: workspace, client: client, binding: item, alias: title, navigate: navigate)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if item.text("kind") == "view", item.text("entry") == "mastodon",
                  client.installations.contains(where:{ $0["id"] == item["installation"] && $0["manifest"]?.fieldID == "mastodon" }) {
            MastoNativePanel(workspace:workspace,client:client,binding:item,title:title)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if client.isMastoTile(item) {
            MastoTile(workspace:workspace,client:client,binding:item,title:title,navigate:navigate)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if let package = client.healthTilePackage(item) {
            HealthTile(workspace: workspace, client: client, binding: item, item: package, title: title, navigate: navigate)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if client.botPackage(for: item) != nil {
            BotChannelPanel(workspace: workspace, client: client, binding: item, alias: title, show: show,
                            sourceActions: sourceActions)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if client.musicSource(for: item) != nil {
            ComponentMusicPanel(workspace: workspace, client: client, binding: item, alias: title)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if client.usesTranslation(item) {
            ComponentTranslationPanel(workspace:workspace,client:client,binding:item,alias:title)
                .environment(\.selectionSource,item)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if client.systemConnector(for: item) != nil {
            ComponentSystemMonitor(workspace: workspace, client: client, binding: item, alias: title, navigate: navigate)
                .environment(\.componentNavigation, route)
                .environment(\.selectionSource,item)
                .id(client.displayEpoch(item).uuidString + item.fieldID)
        } else if HubSpotTileFocus.applies(item,client:client) {
            HubSpotTile(workspace: workspace, client: client, binding: item, title: title, navigate: navigate)
                .id(client.displayEpoch(item).uuidString + item.fieldID + String(workspace.connectionRevision))
        } else if ShopTileFocus.applies(item,client:client) {
            ExternalReportWidget(workspace: workspace, client: client, binding: item, title: title,
                                 target: "shopify", navigate: navigate)
                .id(client.displayEpoch(item).uuidString + item.fieldID + String(workspace.connectionRevision))
        } else if client.serviceWidgetKind(item) != nil {
            ServiceWidgetPanel(workspace:workspace,client:client,binding:item,title:title,navigate:navigate)
                .environment(\.componentNavigation, route)
                .id(client.displayEpoch(item).uuidString + item.fieldID + String(workspace.connectionRevision))
        } else {
            let lease = client.isArtWidget(item) ? String(workspace.connectionRevision) : ""
            ComponentPanel(workspace: workspace, client: client, binding: item, alias: title,
                           label: client.pagePresentation(item).label, inbox: inbox, scroll: scroll, navigate: navigate, daySelection:$daySelection, sourceActions: sourceActions)
                // InboxGroup already remounts the collection on a new lease.
                // Changing both identities can launch a second read on revocation.
                .id(inbox == nil ? client.displayEpoch(item).uuidString + item.fieldID + lease : item.fieldID)
        }
    }
}

extension ComponentJSON {
    var sourceLabel: String {
        let repository = text("source") == "github" ? text("repository") : ""
        let key = String(fieldID.prefix(8))
        let origin = key.isEmpty ? packageOrigin : "\(packageOrigin) (\(key))"
        return repository.isEmpty ? origin : origin + "\n" + repository
    }
}

extension ComponentApprovalSheet {
    init(source: String, approval: ComponentJSON, waiting: Binding<ComponentJSON?>,
         devices: [String] = [], resolve: @escaping (ComponentJSON, Bool) -> Void) {
        self.init(source: source, summary: approval.text("summary"), detail: approval["review"], devices: devices, cancelEffect: .leavePending) { choice in
            guard waiting.wrappedValue == approval else { return }
            waiting.wrappedValue = nil
            // Only an explicit decision settles the request.
            if let choice { resolve(approval, choice) }
        }
    }
}

/// Refresh related sources together. Suppress stale results, but invalidate a
/// denied source immediately, even when the next source has a slow response.
struct PageReadBatch {
    var data = [String:ComponentJSON]()
    var offers = [String:[ComponentJSON]]()
    var failures = [String]()
    // A skipped search is a rendering placeholder, not an empty response.
    var completed = Set<String>()

    /// Invalidate pagination and empty states without retaining a second copy
    /// of the user's draft or any private resource handles.
    static func current(_ completed: Set<String>, page: ComponentPage,
                        from previous: ComponentJSON, to fields: ComponentJSON) -> Set<String> {
        guard previous != fields else { return completed }
        func changed(_ input: ComponentJSON) -> Bool {
            if let object = input.objectValue { return object.values.contains(where: changed) }
            if let array = input.arrayValue { return array.contains(where: changed) }
            guard let path = input.stringValue, path.hasPrefix("$state.") else { return false }
            let key = String(path.dropFirst(7))
            return previous[key] != fields[key]
        }
        return Set(page.sources.compactMap {
            completed.contains($0.fieldID) && !changed($0["input"] ?? .null) ? $0.fieldID : nil
        })
    }

    // A panel may query several independent sources over the same host
    // connection. Keep authorization and provider diagnostics source-specific.
    static func connectionMessage(for error: Error) -> String? {
        guard error is URLError, ExternalServiceState.classify(error) == .offline else { return nil }
        return L10n.text("Could not reach the workspace host. Check the connection and reload.")
    }

    @MainActor
    static func load(_ page: ComponentPage, fields: ComponentJSON,
                     files: PageFileSources? = nil, only: Set<String>? = nil,
                     drive: ComponentDriveListing? = nil,
                     driveActions: ComponentDriveActions? = nil, accountBound: Bool = false,
                     invoke: (ComponentJSON) async throws -> ComponentJSON,
                     accept: (ComponentJSON) throws -> Bool,
                     purge: (String) -> Void) async throws -> Self {
        var batch = Self()
        var unreachable = [String]()
        var connectionFailure: String?
        for (index, source) in page.sources.enumerated() {
            try Task.checkCancellation()
            let id = source.fieldID
            guard only?.contains(id) != false, files?.shouldRead(id,fields:fields) != false else { continue }
            if let driveActions {
                guard driveActions.permitsSource(source) else { continue }
                if id == "list", !driveActions.needsList(after:batch.data["browse"],fields:fields) { continue }
            }
            if drive?.browse != source, let path = source["input"]?["query"]?.stringValue, path.hasPrefix("$state."),
               fields.text(String(path.dropFirst(7))).trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                batch.data[id] = .object(["items":.array([])])
                continue
            }
            do {
                let response = try await invoke(source)
                try Task.checkCancellation()
                if response.text("status") == "denied" {
                    throw ServerError.response(status:403,message:L10n.text("Permission denied."))
                }
                guard try accept(response) else { break }
                var value = response["data"] ?? .null
                if value == .null, response.text("status") == "empty" {
                    value = .object(["items": .array([]), "status": .string("empty")])
                }
                if value != .null, !value.flag("partial"),
                   ["", "ok", "success", "empty"].contains(value.text("status")) {
                    batch.completed.insert(id)
                }
                if let driveActions {
                    batch.data[id] = driveActions.projection(value,source:id,browse:batch.data["browse"],fields:fields)
                } else {
                    batch.data[id] = value
                }
                if driveActions?.mayOfferRecords(id,value:value,fields:fields) != false {
                    batch.offers[id] = response.items("recordOffers")
                }
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                // Localized packages can omit a name. Their internal source IDs
                // are implementation details, not translated user-facing labels.
                let displayName: String
                if page.localized && source.text("name").trimmed.isEmpty {
                    displayName = page.sources.count == 1 ? page.title : L10n.text("Source") + " \(index + 1)"
                } else {
                    displayName = page.localize(source.fieldName)
                }
                if let failure = connectionMessage(for: error) {
                    unreachable.append(displayName)
                    connectionFailure = failure
                    continue
                }
                var reason = accountBound || ExternalServiceState.classify(error) == .timedOut
                    ? ExternalServiceState.operationError(error) : L10n.error(error.localizedDescription)
                if case let ServerError.response(status,_) = error {
                    if status == 401 || status == 404 { throw error }
                    if status == 403 {
                        purge(id)
                        reason = L10n.text("Permission denied.")
                    }
                }
                batch.failures.append(displayName + "\n" + reason)
            }
        }
        try Task.checkCancellation()
        if let connectionFailure {
            let names = unreachable.formatted(.list(type: .and).locale(L10n.locale))
            batch.failures.append(names + "\n" + connectionFailure)
        }
        return batch
    }
}

struct ComponentPanel: View {
    @Environment(\.componentPagePlacement) private var placement
    let workspace: Workspace
    @Environment(\.dashboardWidgetSize) private var widgetSize
    @Environment(\.desktopPalette) private var palette
    @Environment(\.stripeTileFocus) private var stripeFocus
    @Environment(\.xeroTileFocus) private var xeroFocus
    @Environment(\.projectWidgetFocus) private var projectFocus
    @Environment(\.shopTileFocus) private var shopFocus
    @Environment(\.hubSpotTileFocus) private var hubSpotFocus
    @ViewState private var review: InboxReview?
    @ViewState private var received: InboxAttachments?
    @ViewState private var saveReceipt: ComponentJSON?
    @ViewState private var filePreview: ComponentFilePreview?
    @ViewState private var fileCopy: ComponentFileCopy?
    @ViewState private var contentPreview: ComponentContentPreview?
    @ViewState private var rss: RSSSnapshot?
    private var isHealthReview: Bool {
        binding.text("kind") == "view" && ["polar", "googlehealth"].contains(binding.text("entry")) &&
            client.members.contains { $0["id"] == binding["installation"] && $0["manifest"]?.fieldID == "health" }
    }
    private var isRSS: Bool { client.rssConnector(for:binding) != nil }
    private var online: Bool { workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition }

    @ViewState private var inViewport = false
    @ViewState private var observation = UUID()
    @ViewState private var projection: Task<Void, Never>?
    @ViewState private var delivered: UUID?
    @ViewState private var widgetTiming: WidgetCacheTiming?

    private var widgetInput: UUID? {
        guard isWidget && online && canRead else { return nil }
        return client.widgetValue(binding)
    }

    private func present(_ input: UUID?) async {
        let previous = projection
        previous?.cancel()
        guard let input, !Task.isCancelled else { return }
        // Joining the cancelled task avoids losing an event to its busy flag.
        // A notification arriving during this await invalidates this task too.
        await previous?.value
        // A user action can still be completing when its commit arrives.
        // Let it finish, then retire derived results without replaying it.
        await work?.value
        guard !Task.isCancelled, input == widgetInput else { return }
        let task = Task { @MainActor in
            guard !Task.isCancelled, input == widgetInput, !busy else { return }
            if input != delivered {
                form.result = nil
                data = [:]
                offers = [:]
                highlight = nil
                rss = nil
                widgetTiming = nil
            }
            await refresh()
            if !Task.isCancelled, input == widgetInput { delivered = input }
        }
        projection = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if !Task.isCancelled { projection = nil }
    }

    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    let label: String
    let inbox: InboxAccount?
    @ViewState private var standaloneWriter: InboxAccount?
    @ViewState private var mailSources: InboxSources?
    @ViewState private var mailReads = InboxSourceReads()
    var scroll: ScrollViewProxy? = nil
    let navigate: (String) -> Bool
    @Binding var daySelection: WidgetDaySelection?
    var continuedMail: MailReplyDraft? = nil
    @ViewState private var blogger = BloggerEditor()
    private var isBlogger: Bool { binding.text("kind") == "view" && binding.text("entry") == "blogger" }
    var requestedDay: String? = nil
    @ViewState private var page: ComponentPage?
    @ViewState private var form = ComponentActionForm()
    @ViewState private var serviceDraft: ComponentServiceDraft?
    @ViewState private var confluenceBook = ConfluenceNotebook()
    private var confluenceView: Bool { !isWidget && binding.text("entry") == "confluence" }
    private var isHubSpotView: Bool {
        !isWidget && (binding.text("entry") == "hubspot" || client.bindings.contains {
            $0["id"] == binding["connector"] && $0.text("entry") == "hubspot"
        })
    }
    private var draftExpired: Bool {
        guard let serviceDraft, let page else { return false }
        if isHubSpotView, let name = form.actionID,
           HubSpotNativeAccess(client,binding:binding,page:page)?.allowed.contains(name) != true { return true }
        return !serviceDraft.current(client,binding:binding,page:page,online:online)
    }

    @ViewState private var metPreview: MetPreview?
    @ViewState private var comparisonApproval: ComponentJSON?

    private var comparison: ComponentComparison? {
        guard let key = comparisonApproval, let result = form.result,
              let action = form.actionID.flatMap({ page?.action($0) }) else { return nil }
        return ComponentComparison(workspace: workspace, client: client, binding: binding,
                                   action: action, result: result, approval: key)
    }

    @ViewState private var serviceLinks: ComponentServiceLinks?
    @ViewState private var metSelection: MetSelection?
    private var cardAccess: CardDAVAccess? {
        guard binding.text("entry") == "carddav", !isWidget else { return nil }
        return online ? CardDAVAccess.resolve(client, binding: binding) : .closed
    }
    @ViewState private var cardOffer: CardDAVOffer?
    @ViewState private var cardReceipt: CardDAVPage.Receipt?
    @ViewState private var drivePaging = ComponentDrivePaging()
    @ViewState private var data = [String: ComponentJSON]()
    @ViewState private var currentSources = Set<String>()
    @ViewState private var offers = [String: [ComponentJSON]]()
    @ViewState private var message: String?
    @ViewState private var waiting: ComponentJSON?
    @ViewState private var formReceipt: UUID?
    @ViewState private var busy = false
    @ViewState private var applying = false
    @ViewState private var uncertain = false
    @ViewState private var appleWrite: AppleWriteReceipt?
    @ViewState private var templateChoice = IWorkTemplateChoice()
    @ViewState private var work: Task<Void, Never>?
    @ViewState private var fileSources: PageFileSources?
    @ViewState private var locationPicks = PageLocationPicks()
    @ViewState private var pendingReads = Set<String>()
    @ViewState private var selectionRead: Task<Void, Never>?
    @ViewState private var fileReceipt: ComponentJSON?
    @ViewState private var nextcloudStage: NextcloudStagedFile?
    private var nextcloudStorage: ComponentStorageContext? {
        client.isNextcloudFiles(binding) ? client.storageContext(binding) : nil
    }
    @Environment(\.scenePhase) private var phase

    @ViewState private var highlight: (source:String, record:String)?
    private var pendingSelection: NoticeSelection? {
        guard !isWidget, client.noticeSelection?.view == binding.fieldID else { return nil }
        return client.noticeSelection
    }

    private var accountBound: Bool {
        client.bindings.contains { $0["id"] == binding["connector"] && $0["area"] == binding["area"] &&
            $0["installation"] == binding["installation"] && $0.text("kind") == "connector" && $0["connection"] != nil }
    }

    private func operationError(_ error: Error) -> String {
        if accountBound || ExternalServiceState.classify(error) == .timedOut {
            return ExternalServiceState.operationError(error)
        }
        return PageReadBatch.connectionMessage(for: error) ?? L10n.error(error.localizedDescription)
    }

    private var isWidget: Bool { binding.text("kind") == "widget" }
    private var isShopView: Bool {
        !isWidget && (binding.text("entry") == "shopify" || client.bindings.contains {
            $0["id"] == binding["connector"] && $0.text("entry") == "shopify"
        })
    }
    private var isMetric: Bool { isWidget && client.usesCellMetric(binding) }
    private var isArtWidget: Bool { client.isArtWidget(binding) }
    private var canRead: Bool {
        if isArtWidget { return client.canShowArtWidget(binding, online: online, visible: inViewport) }
        if isRSS { return online && (!isWidget || inViewport) }
        guard isMetric else { return !isWidget || inViewport }
        return inViewport && phase == .active && workspace.isConnected &&
            workspace.connectionError == nil && !workspace.hasPendingTransition && workspace.files.board.host != nil
    }
    private func clearMetric() {
        data = [:]
        offers = [:]
        form.result = nil
    }

    private func route(_ target: String) -> ComponentNavigationRoute {
        .resolve(target, from: binding, client: client, online: online,
                 allowsDirect: requestedDay == nil && continuedMail == nil && !isStripeView)
    }

    private var destination: String? {
        guard isWidget, let target = page?.content["target"]?.stringValue,
              case .direct = route(target) else { return nil }
        return target
    }

    private var title: String {
        guard let page else { return alias }
        let installation = client.installations.first { $0.fieldID == binding.text("installation") }
        let entryName = installation?["manifest"]?.items(binding.text("kind") + "s")
            .first { $0.fieldID == binding.text("entry") }?.fieldName
        if alias == entryName || alias == installation?.componentCopy.message(binding.text("kind") + "." + binding.text("entry") + ".name") || alias.isEmpty || alias == binding.fieldID { return page.title }
        return alias
    }

    private var isStripeView: Bool {
        !isWidget && (binding.text("entry") == "stripe" || client.bindings.contains {
            $0["id"] == binding["connector"] && $0.text("entry") == "stripe"
        })
    }

    private func stripeAccess(_ page: ComponentPage) -> StripeNativeAccess? {
        guard let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
              let access = StripeNativeAccess(client,binding:binding,page:page),
              form.fields.text("resource") == access.account else { return nil }
        return access
    }

    @ViewBuilder private func stripePanel(_ page: ComponentPage) -> some View {
        if let access = stripeAccess(page), let lease = serviceDraft {
            let read = StripeNativeResult(form,account:access.account)
            let controls = StripeNativeControls(allowed:access.allowed,result:read) { intent in
                guard !busy, work == nil, !uncertain, waiting == nil, lease == serviceDraft,
                      access == stripeAccess(page), let read, access.allowed.contains(read.operation),
                      read == StripeNativeResult(form,account:access.account) else { return }
                switch intent {
                case let .turn(target):
                    guard let fields = read.turning(to:target) else { return }
                    form.fields = fields
                    form.clearSubmission()
                    serviceLinks = nil
                    perform(read.operation,row:.null)
                case let .prefill(id):
                    guard let fields = read.selecting(id,allowed:access.allowed) else { return }
                    updateFields(fields)
                }
            }
            ComponentRenderer(page:page,data:[:],state:Binding(get:{form.fields},set:updateFields),
                              result:read?.output,resultAction:read?.operation,perform:perform,navigate:{ _ in },
                              binding:binding,connector:client.bindings.first { $0["id"] == binding["connector"] },
                              serviceLinks:serviceLinks,userEdited:{ form.userEdited($0) },stripe:controls)
                .disabled(busy || waiting != nil || work != nil || uncertain)
                .privacySensitive()
        } else if !busy {
            Text(L10n.text("Check the sandbox connection, account and read access in Area settings, then reload.",
                id: "dashboard.stripeAccess", language: page.copy.controlLanguage))
        }
    }

    private var isXeroView: Bool {
        !isWidget && (binding.text("entry") == "xero" || client.bindings.contains {
            $0["id"] == binding["connector"] && $0.text("entry") == "xero"
        })
    }

    @ViewBuilder private func xeroPanel(_ page: ComponentPage) -> some View {
        if let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
           let access = XeroNativeAccess(client,binding:binding,page:page), !access.allowed.isEmpty {
            let snapshot = form
            XeroNativePanel(workspace:workspace,client:client,binding:binding,page:page,lease:lease,access:access,form:$form) { read in
                guard online, !busy, !uncertain, waiting == nil,
                      let (id, fields) = read.prepare(snapshot,allowed:access.allowed,tenants:access.tenants),
                      let action = page.action(id) else { return }
                launch {
                    guard lease == serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                          access == XeroNativeAccess(client,binding:binding,page:page),
                          snapshot.actionID == form.actionID, snapshot.fields == form.fields,
                          snapshot.submittedFields == form.submittedFields, snapshot.result == form.result else { return }
                    form.fields = fields
                    await apply { try await invoke(action,row:.null,readOnly:false) }
                }
            }
            .disabled(busy || waiting != nil || work != nil || uncertain)
        } else if !busy {
            Text(L10n.text("Reconnect Xero, allow Organisations and display in Area settings, then reload.",
                id: "dashboard.xeroAccess", language: page.copy.controlLanguage))
        }
    }

    private var continuationSources: Set<String> {
        guard !currentSources.isEmpty, !isWidget, online, !uncertain, message == nil,
              client.bindings.contains(binding), !client.pagePresentation(binding).needsReview
        else { return [] }
        return currentSources
    }

    private var pendingReview: PageReviewBookmarks.Ticket? {
        workspace.pageReviews.ticket(for: binding, planner: false, in: workspace, client: client)
    }

    private func openReview(_ ticket: PageReviewBookmarks.Ticket) -> some View {
        PageReviewLink(workspace: workspace, client: client, ticket: ticket) { review, allow in
            guard formReceipt == ticket.id, form.actionID != nil, form.submittedFields == form.fields else { return false }
            resolve(review.response, allow: allow, reopening: review)
            return true
        } report: { message = $0 }
        .id(ticket.id)
        .disabled(busy || work != nil)
    }

    var sourceActions: ComponentPageSourceActions? = nil

    private func unsubscribe(_ feed: RSSSnapshot) -> some View {
        RSSUnsubscribe(client: client, connector: feed.reader.connector, datasetRevision: feed.revision,
                       retainHistory: feed.feed?["retain"]?.boolValue, error: $message)
            .disabled(busy || waiting != nil || uncertain || pendingReview != nil)
    }

    @ViewBuilder private var panelContent: some View {
        if isWidget { widgetPanel }
        else {
            let ticket = pendingReview
            VStack(alignment: .leading, spacing: 0) {
                ComponentPageSurface(title: title) {
                    pageActions.disabled(ticket != nil)
                } content: {
                    if let ticket, waiting == nil { openReview(ticket) }
                    pagePanel.disabled(ticket != nil)
                }
                if let sourceActions {
                    ComponentPageFooter {
                        if online && isRSS {
                            RSSGroups(client: client, current: binding, open: sourceActions.open)
                            if page != nil, let rss, rss.reader.connector == client.rssConnector(for: binding) {
                                unsubscribe(rss)
                            }
                        }
                        sourceActions.manage
                    }.id(client.epoch)
                }
            }
        }
    }

    /// Only a live dashboard card owns these controls and read lifecycle.
    /// The gallery renders the same face from an inert sample, without a panel.
    private var widgetPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                let name = Text(verbatim: title).desktopUIFont(.headline)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let destination {
                    Button { open(destination) } label: { name }
                        .buttonStyle(.plain)
                        .help(L10n.text("Open view"))
                } else {
                    name.help(title)
                }
            }
            .frame(height: 24)
            Group {
                if let ticket = pendingReview {
                    if waiting == nil { openReview(ticket) }
                } else {
                    widgetContents.disabled(busy || waiting != nil || uncertain)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .padding(14)
        .foregroundStyle(palette.text.color)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if let destination, !ProjectWidgetFocus.applies(binding, client: client) {
                Button { open(destination) } label: {
                    Color.clear.contentShape(.rect)
                }.buttonStyle(.plain).accessibilityHidden(true)
            }
        }
        .background(palette.shade.color)
        .clipShape(.rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14).strokeBorder(palette.edge.color).allowsHitTesting(false)
        }
        .privacySensitive()
    }

    private func widgetStatus(_ state: WidgetFaceState, _ text: String? = nil) -> some View {
        WidgetFaceContent(model: .init(title: title, size: widgetSize, state: state, message: text,
                                       language: page?.copy.controlLanguage ?? DesktopLocalization.shared.language))
            .help(text ?? title)
    }

    @ViewBuilder private var widgetContents: some View {
        if !online {
            widgetStatus(.offline)
        } else if !inViewport || busy || (widgetInput != nil && delivered != widgetInput) {
            widgetStatus(.loading)
        } else if let message {
            widgetStatus(.error, message)
        } else if !canRead {
            if isMetric && workspace.files.board.host == nil {
                widgetStatus(.loading, L10n.text("Waiting for the workspace host."))
            } else {
                widgetStatus(.denied, L10n.text("Check the source and page for this widget."))
            }
        } else if let page {
            if isRSS {
                if let rss {
                    WidgetCacheDisplay(timing: widgetTiming) { date in
                        let age = widgetTiming?.age(at: date)
                        if age == .unavailable {
                            widgetStatus(.error, L10n.text("Feed unavailable", id: "widget.rss.unavailable"))
                        } else {
                            RSSContent(page: page, snapshot: rss, result: form.result, perform: perform,
                                       stale: age == .stale)
                        }
                    }
                } else { widgetStatus(.loading) }
            } else if let mail = client.mailWidget(binding) {
                if let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
                   let account = mail.account(for: connector, client: client) {
                    WidgetCacheDisplay(timing: widgetTiming) { date in
                        let value = data[mail.counter.rawValue]
                        MailWidgetContent(counter: mail.counter, account: account, page: page,
                                          response: widgetTiming?.mail(value, at: date) ?? value,
                                          accountLabel: client.accountLabel(account))
                    }
                } else { widgetStatus(.setup, MailWidget.setupHint) }
            } else if isArtWidget {
                if let saved = data["saved"], !saved.items("items").isEmpty {
                    ArtWidgetContent(page: page, rows: saved.items("items")).id(saved["revision"]?.intValue)
                } else { widgetStatus(.empty, page.emptyMessage) }
            } else if let notice = client.serviceDocuments(binding)?.notice(on: binding) {
                widgetStatus(.denied, notice)
            } else {
                widgetReading(page)
            }
        } else { widgetStatus(.loading) }
    }

    @ViewBuilder private func widgetReading(_ page: ComponentPage) -> some View {
        let shown = displayData
        let issues = Set(shown.values.compactMap(ExternalServiceState.notice).filter { accountBound || $0 == .timedOut })
        if let issue = ExternalServiceState.allCases.first(where: issues.contains) {
            widgetStatus(.error, issue.message)
        } else {
            let credit = OpenMeteoAttribution(client: client, binding: binding, page: page, data: shown)
            VStack(alignment: .leading, spacing: 4) {
                WidgetLive(title: title, page: page, data: shown, fields: form.fields,
                           openDay: dayAction, navigate: open, result: displayedResult(page),
                           resultAction: form.actionID, perform: perform,
                           driveLabels: client.driveWidgetLabels(binding), webDAVOperations: client.webDAVOperations(binding),
                           cloudflareOperations: client.cloudflareOperations(binding), showsAttribution: credit != nil)
                if let credit { credit }
            }
        }
    }

    @ViewBuilder private var pageActions: some View {
        if placement == .account, let inbox {
            Label(inbox.label, systemImage: "person.crop.circle").desktopUIFont(.headline)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        let loading = busy || selectionRead != nil || mailReads.loading
        ProgressView().controlSize(.small).opacity(loading ? 1 : 0).accessibilityHidden(!loading)
        ComponentSourceButton(workspace: workspace, client: client, binding: binding)
        Button { launch { form.result = nil; await refresh() } } label: {
            Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
        }.labelStyle(.iconOnly).help(L10n.text("Reload"))
            .buttonStyle(DesktopIconButtonStyle())
            .accessibilityIdentifier("component-reload-" + binding.fieldID)
            .disabled(review != nil || busy || waiting != nil || work != nil || !online || ((isMetric || isArtWidget) && !canRead))
    }

    private var pagePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !isWidget && online && page != nil {
                ComponentCollaborationPanel(workspace:workspace,client:client,binding:binding)
            }
            if let requestedDay, let forecast = data["forecast"] {
                ForecastCoverage(day:requestedDay, dates:(0...2).map { forecast.text("day" + String($0)) })
            }
            if placement != .account, let inbox = inbox ?? standaloneWriter, continuedMail == nil {
                Label(inbox.label,systemImage:"person.crop.circle").desktopUIFont(.headline)
                    .textSelection(.enabled)
            }
            if let message {
                Text(message).foregroundStyle(DesktopWarning()).textSelection(.enabled)
                    .id("component-status-" + binding.fieldID)
            }
            if let appleWrite, form.result == nil, !uncertain, message == nil {
                Label(appleWrite.message,systemImage:"checkmark.circle").foregroundStyle(DesktopSecondary())
            }
            ForEach(mailReads.failures.keys.sorted(),id:\.self) { id in
                Text(mailReads.failures[id] ?? "").foregroundStyle(DesktopWarning()).textSelection(.enabled)
            }
            if isRSS {
                if !online { Text(L10n.text("Offline")).foregroundStyle(DesktopSecondary()) }
                else if let page, let rss {
                    if !isWidget, sourceActions == nil { unsubscribe(rss) }
                    RSSContent(page:page,snapshot:rss,result:form.result,perform:perform)
                        .disabled(busy || waiting != nil || uncertain)
                }
            } else if let page, let batch = review {
                InboxReviewView(review:batch.binding(in:$review),page:page,
                    folders:mailReads.data["folders"]?.items("items") ?? [],
                    pending:busy || waiting != nil,submit:submitReviewed,close:closeReview)
                    .disabled(busy || waiting != nil)
            } else if let page, isStripeView {
                stripePanel(page)
            } else if let page, isXeroView {
                xeroPanel(page)
            } else if let page {
                let driveActions = client.driveActions(binding)
                let documents = client.serviceDocuments(binding)
                if let notice = documents?.notice(on:binding), !busy {
                    Label(notice,systemImage:"lock").desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal:false,vertical:true)
                }
                let issues: Set<ExternalServiceState> = inbox == nil && standaloneWriter == nil
                    ? Set(data.values.compactMap(ExternalServiceState.notice).filter { accountBound || $0 == .timedOut })
                    : []
                if message == nil && !busy {
                    ForEach(ExternalServiceState.allCases.filter(issues.contains), id:\.self) { issue in
                        Text(issue.message).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                            .fixedSize(horizontal:false,vertical:true)
                    }
                }
                let allowsEmptyMessage = documents?.notice(on:binding) == nil && issues.isEmpty && (driveActions == nil || ["ok","empty"].contains(data["browse"]?.text("status") ?? ""))
                if !isHealthReview && allowsEmptyMessage && inbox == nil && standaloneWriter == nil &&
                    online && !busy && selectionRead == nil && waiting == nil && !uncertain && message == nil &&
                    page.primaryListEmpty(data: data.filter { currentSources.contains($0.key) }, fields: form.fields) {
                    Text(page.emptyMessage ?? L10n.text("No results")).foregroundStyle(DesktopSecondary())
                }
                let storage = client.storageContext(binding)
                if let storage {
                    let folders = client.storageFolders(storage,page:page,binding:binding,fields:form.fields,data:data)
                    ComponentStorageToolbar(storage:storage,folders:folders,
                                            accountLabel:client.accountLabel(storage.account),
                                            hostLabel:workspace.deviceLabel(workspace.files.board.host)) { path in
                        guard let folders, !busy, waiting == nil, !uncertain, work == nil,
                              client.storageContext(binding) == storage,
                              client.storageFolders(storage,page:page,binding:binding,fields:form.fields,data:data) == folders,
                              let next = folders.moving(to:path,fields:form.fields) else { return }
                        stopReading()
                        updateFields(next)
                        data[folders.source] = nil
                        offers[folders.source] = nil
                        fileReceipt = nil
                        launch { await refresh() }
                    }.disabled(busy || waiting != nil || uncertain)
                }
                if let stage = nextcloudStage, stage.storage == storage, stage.epoch == client.epoch {
                    LabeledContent {
                        Text(verbatim: stage.name).textSelection(.enabled)
                    } label: {
                        Label(L10n.text("Temporary copy"), systemImage: "doc")
                    }.desktopUIFont(.callout).privacySensitive()
                }
                if form.actionID == "details", page.action("details")?.text("operation") == "get",
                   let row = form.submittedRow, let detail = form.result,
                   let selection = CalendarReminderSelection(detail: detail, row: row) {
                    CalendarReminderHandoff(workspace: workspace, client: client, binding: binding, selection: selection)
                        .disabled(!online || busy || waiting != nil || uncertain)
                }
                let shown = displayData
                if isHubSpotView { hubSpotPanel(page) }
                if confluenceView { confluencePanel(page) }
                if isShopView { shopPanel(page) }
                if !isWidget, LarkNativeAccess.origins[binding.text("entry")] != nil {
                    larkPanel(page)
                }
                if !isWidget, online, let serviceDraft,
                   serviceDraft.current(client,binding:binding,page:page,online:online),
                   ProjectRowSelection.lists[binding.text("entry")] != nil {
                    let current = form
                    let submit: (String,ComponentJSON) -> Void = { performProjectAction($0,row:$1,from:current) }
                    Group {
                        ProjectSelectionPanel(client:client,binding:binding,page:page,form:$form,lease:serviceDraft)
                        if binding.text("entry") == "trello" {
                            ProjectTrelloBoard(client:client,binding:binding,page:page,form:current,
                                               working:busy || waiting != nil || work != nil,
                                               perform:submit,reload:{ perform("cards",row:.null) })
                        } else if binding.text("entry") == "jira" {
                            JiraFieldsPanel(client:client,binding:binding,page:page,form:current,perform:submit)
                        }
                    }.disabled(busy || waiting != nil || uncertain)
                }
                if isBlogger { bloggerPanel(page) }
                let credit = OpenMeteoAttribution(client: client, binding: binding, page: page, data: shown)
                if let metPreview, form.actionID == "object", let result = form.result,
                   metPreview.detail == MetPreviewDetail(result), metPreview.active() {
                    MetPreviewPanel(preview: metPreview, language: page.copy.controlLanguage)
                        .id(metPreview.scope)
                        .onAppear { scroll?.scrollTo(metPreview.scope, anchor: .top) }
                }
                ComponentRenderer(page: page, data: shown, state: Binding(get:{form.fields},set:{ updated in updateFields(updated) }),
                                  result: displayedResult(page),
                                  resultAction: cardReceipt?.action ?? form.actionID,
                                  detachedReceipt: cardReceipt?.value ?? fileReceipt, perform: perform, navigate: open, binding: binding,
                                  connector: client.bindings.first { $0.fieldID == binding.text("connector") },
                                  workspaceHostSymbol: workspace.serverDeviceSymbol,
                                  appleDevice: { id in
                                      workspace.state.devices.contains(where: { $0.id == id }) ? workspace.deviceLabel(id) : nil
                                  },
                                  documents: client.documents,offers:offers,
                                  refresh: { launch { form.result = nil; await refresh() } },
                                  drive:driveControls(page),
                                  inbox:inbox ?? standaloneWriter, received:received, saveReceipt:saveReceipt,
                                  resetReceived:{ clearReceived() }, selectMessages:selectMessages, highlightedRecord:highlight,
                                  openDay:dayAction,
                                  clearReceipt:clearReceipt, scroll:scroll, git:gitPage(page,data:data), github:githubPulls(page),
                                  completedAppleWrite:completedAppleWrite, templates:templateControls, mailReplyMenu:mailReplyMenu,
                                  driveActions:driveActions, serviceDocuments:documents, storage:storage, driveLabels:client.driveWidgetLabels(binding),
                                  webDAVOperations:client.webDAVOperations(binding),
                                  cloudflareOperations:client.cloudflareOperations(binding),
                                  vercelOperations:client.vercelOperations(binding),
                                  stagedMailRow:ComponentMailProfile(rawValue:binding.text("entry"))?.sending == true
                                    ? form.stagedMailRow(page) : nil, locationContext:locationContext, openMeteo:credit,
                                  comparison: comparison, serviceLinks: serviceLinks, metSelection: metSelection,
                                  userEdited: serviceDraft == nil ? nil : { form.userEdited($0) }, cardAccess: cardAccess,
                                  currentSources: issues.isEmpty ? continuationSources : [],
                                  readSummary: readSummary(page))
                    .disabled(busy || waiting != nil || uncertain)
                if let cardOffer, cardOffer.read.expires != nil, form.actionID == "emails",
                   form.result != nil, form.submittedFields == form.fields, cardOffer.read.source.page == binding {
                    CardDAVHandoff(workspace: workspace, client: client, offer: cardOffer)
                        .id(cardOffer.read.approval.stringValue)
                        .disabled(busy || waiting != nil || uncertain)
                }
                if let credit { credit }
                if let output = displayedResult(page), !page.rendersResult {
                    ComponentResult(output: output)
                }

            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(.desktopFlat)
    }

    private var presentedPanel: some View {
        panelContent
        .sheet(isPresented: Binding(get: { waiting != nil }, set: { if !$0 { waiting = nil } })) {
            if let approval = waiting {
                ComponentApprovalSheet(source: label, approval: approval, waiting: $waiting,
                                       devices: approval["executionDevice"] == nil ? DecisionDevices.localReview(in: workspace) :
                                        DecisionDevices(approval).labels(in:workspace,reviewing:true), resolve: { resolve($0, allow: $1) })
                    .interactiveDismissDisabled()
                    .task {
                        guard let result = await client.pickup(approval, binding: binding, visible: {
                            waiting == approval && online && client.bindings.contains(binding)
                        }, accessLost: {
                            if serviceDraft != nil { discardPage() }
                        }), waiting == approval else { return }
                        waiting = nil
                        if result.text("status") == "unknown" {
                            message = result.pickupNotice
                            return
                        }
                        if let id = UUID(uuidString: approval.text("approval")) { workspace.pageReviews.clear(id) }
                        formReceipt = nil
                        if serviceDraft != nil && result.text("status") == "denied" {
                            if !rejectServiceAction(result) { discardPage(denied: true) }
                        } else if let notice = result.pickupNotice {
                            checkTemplateAccess(result)
                            message = notice
                            if result.text("status") == "ok" { rememberAppleWrite() }
                            uncertain = result.text("status") == "unknown"
                            if isBlogger {
                                if result.text("status") == "ok", let name = form.actionID,
                                   BloggerAccess.writes.contains(name) { uncertain = true }
                                blogger.invalidate()
                                form.clearSubmission()
                            }
                        } else {
                            launch { await apply(approval: approval["approval"]) { result } }
                        }
                    }
                    .id(approval.text("approval"))
            }
        }
        .sheet(item:$filePreview) { item in
            ComponentFilePreviewSheet(item:item, host:workspace.deviceLabel(workspace.files.board.host),
                active:item.epoch == client.epoch && filePreview?.id == item.id &&
                    client.bindings.contains(binding) && !client.pagePresentation(binding).needsReview && online &&
                    client.permitsOpenBitmap(item,page:binding) &&
                    client.serviceDocuments(binding)?.allowed.contains("preview") != false,
                server:try? workspace.authenticated())
                .managementSheetSize()
        }
        .sheet(item:$fileCopy) { item in
            ComponentFileCopySheet(item:item,source:workspace.deviceLabel(item.host),
                receiver:workspace.deviceLabel(item.device),server:try? workspace.authenticated()) {
                guard item.epoch == client.epoch, fileCopy?.id == item.id, client.bindings.contains(binding),
                      client.areaEnabled, binding.flag("enabled"), !client.pagePresentation(binding).needsReview,
                      workspace.files.board.host == item.host, workspace.deviceID == item.device,
                      workspace.isConnected, workspace.connectionError == nil, !workspace.hasPendingTransition
                else { return nil }
                return workspace.files.protected
            }
        }
        .sheet(item:$contentPreview) { item in
            ComponentContentSheet(item:item,label:label) {
                item.epoch == client.epoch && contentPreview?.id == item.id && client.bindings.contains(binding) &&
                    !client.pagePresentation(binding).needsReview && online
            }
            .managementSheetSize()
        }
        .environment(\.selectionSource,binding)
        .environment(\.componentNavigation, route)
        .environment(\.plotExportLease, PlotExportLease(workspace:workspace,client:client,binding:binding))
    }

    private var editorHasChanges: Bool {
        guard let page, let editor = page.editor else { return false }
        if let continuedMail { return continuedMail.hasEdits(form, page: page) }
        if form.submittedFields == form.fields, form.submittedRow == .null,
           let name = form.actionID, editor.saved(page.action(name), result: form.result) { return false }
        return !form.edited.isDisjoint(with: editor.fields)
    }

    private var monitoredPanel: some View {
        presentedPanel
        .background {
            // Only an enclosing editor consumes these flags. Do not install
            // another sheet dismissal handler on an embedded component.
            Color.clear
                .preference(key: SettingsDraftKey.self, value: editorHasChanges)
                .preference(key: SettingsBusyKey.self, value: applying || waiting != nil)
        }
        .onChange(of:visibleMailSources) { updateMailReads() }
        .onChange(of: form.fields) { previous, current in
            // Native editors can also update form.fields outside updateFields.
            if !busy, let page, previous != .object([:]), !currentSources.isEmpty {
                currentSources = PageReadBatch.current(currentSources, page: page, from: previous, to: current)
            }
        }
        .onChange(of: templateSource) { before, after in
            guard let before, before != after else { return }
            templateChoice.invalidate(before.field, form: &form)
            waiting = nil
        }
        .onChange(of:nextcloudStorage) { before, after in
            if before != nil && before != after { clearDriveAccess() }
        }
        .task(id:nextcloudStage?.id) {
            guard let stage = nextcloudStage else { return }
            do { try await Task.sleep(until:stage.deadline,clock:.continuous) } catch { return }
            if nextcloudStage?.id == stage.id { clearReceipt() }
        }
        .onChange(of:client.serviceDocuments(binding)) { previous, current in
            if previous != nil && previous != current { clearDriveAccess() }
        }
        .onChange(of:driveListing) { previous, current in
            if page != nil && previous != nil && current != previous { clearDriveAccess() }
        }
        .onChange(of:uncertain) {
            if uncertain && page?.editor != nil { scroll?.scrollTo("component-status-" + binding.fieldID,anchor:.top) }
        }
        .task(id:received?.expiry) {
            guard let deadline = received?.expiry else { return }
            do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
            if received?.expiry == deadline { clearReceived() }
        }
        .onChange(of:workspace.workspaceResetRevision) { clearReceived(revoke:true); filePreview = nil; fileCopy = nil; contentPreview = nil }
        .onChange(of:workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition) {
            clearReceived(revoke:true)
            fileCopy = nil
            if !online && (driveListing != nil || nextcloudStorage != nil || client.serviceDocuments(binding) != nil) { clearDriveAccess() }
        }
        .onChange(of:draftExpired) {
            if draftExpired { work?.cancel(); discardPage() }
        }
        .task(id:serviceDraft?.deadline(in:client)) {
            guard let deadline = serviceDraft?.deadline(in:client) else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled, deadline == serviceDraft?.deadline(in:client) {
                work?.cancel()
                discardPage()
            }
        }
        .onChange(of:ChatSession(workspace)) {
            if serviceDraft != nil { work?.cancel(); discardPage() }
            clearLocationPicks()
            filePreview = nil
            contentPreview = nil
        }
        .onChange(of:workspace.files.board.host) {
            if nextcloudStorage != nil { clearDriveAccess() }
            clearLocationPicks()
            clearReceived(revoke:true)
            filePreview = nil
            fileCopy = nil
            contentPreview = nil
            if isMetric { clearMetric() }
        }
        .onChange(of:client.epoch) {
            if nextcloudStorage != nil { clearDriveAccess() }
            clearLocationPicks()
            clearReceived(revoke:true)
            filePreview = nil
            fileCopy = nil
            contentPreview = nil
        }
    }

    var body: some View {
        monitoredPanel
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            if isWidget {
                inViewport = visible
                client.widgetValues.observe(binding.fieldID, reader: observation, visible: visible)
            }
        }
        .onChange(of:canRead) {
            if isMetric && !canRead { work?.cancel(); clearMetric() }
            if isArtWidget && !canRead { work?.cancel(); data = [:] }
            if isRSS && !canRead { work?.cancel(); rss = nil; contentPreview = nil; waiting = nil }
        }
        .task(id: !isWidget && canRead) {
            if !isWidget && canRead { await refresh() }
        }
        .task(id: widgetInput) {
            if isWidget { await present(widgetInput) }
        }
        .onChange(of: pendingSelection != nil && !busy && waiting == nil && !uncertain) {
            if pendingSelection != nil && !busy && waiting == nil && !uncertain {
                launch { await refresh() }
            }
        }
        .onDisappear {
            if isWidget {
                projection?.cancel()
                client.widgetValues.observe(binding.fieldID, reader: observation, visible: false)
            }
            if isHubSpotView { work?.cancel(); discardPage() }
            if confluenceView {
                work?.cancel()
                confluenceBook = ConfluenceNotebook()
                discardPage()
            }
            if isShopView || nextcloudStorage != nil || (!isWidget && LarkNativeAccess.origins[binding.text("entry")] != nil) { discardPage() }
            if isXeroView || isStripeView { work?.cancel(); discardPage() }
            clearReceived(revoke:true)
            filePreview = nil
            fileCopy = nil
            contentPreview = nil
            if isBlogger { discardPage() }
            if isMetric { clearMetric() }
            if isArtWidget { data = [:] }
            stopReading()
            work?.cancel()
            work = nil
        }
    }

    private var mailReplyMenu: MailReplyMenu? {
        guard let profile = ComponentMailProfile(rawValue:binding.text("entry")), !profile.sending,
              (inbox ?? standaloneWriter)?.operations.contains("compose") == true,
              !form.fields.text("source").isEmpty, !form.fields.text("sourceTitle").isEmpty else { return nil }
        return MailReplyMenu(workspace:workspace,client:client,source:binding,fields:form.fields)
    }

    private var selectMessages: (() -> Void)? {
        guard let inbox, let page,
              let draft = InboxReview(epoch:client.epoch,account:inbox,rows:data["inbox"]?.items("items") ?? [],
                                      actions:page.content.items("actions"),controls:page.controls) else { return nil }
        return {
            clearReceived()
            form.result = nil
            // Returning from review creates a fresh list with no expanded row.
            if let list = page.controls.first(where:{ $0.text("source") == "inbox" && $0.text("type") == "list" }) {
                form.fields = ComponentPage.reset(list.items("children"),in:form.fields,defaults:page.content["state"])
            }
            review = draft
        }
    }

    private func closeReview() {
        guard !busy, waiting == nil else { return }
        let changed = review?.action != nil
        review = nil
        if changed {
            form.result = nil
            form.fields = form.fields.updating("destination",.string(""))
            data["inbox"] = nil
            launch { await refresh() }
        }
    }

    private func submitReviewed() {
        guard !busy, work == nil, waiting == nil, !uncertain,
              let action = review?.action, let row = review?.take(epoch:client.epoch,binding:binding) else { return }
        if let review { form.fields = review.fields(for:form.fields) }
        perform(action.fieldID,row:row)
    }

    private var visibleMailSources: Set<String> {
        guard let page, let mailSources else { return [] }
        return mailSources.visible(on:page,fields:form.fields,review:review)
    }

    private func updateMailReads() {
        guard let page, mailSources != nil else { return }
        let visible = visibleMailSources
        if !visible.contains("filelist"), locationPicks.hasRow(source:"filelist") {
            locationPicks.set(nil,source:"filelist",field:"")
            if form.actionID == "fileinspect" { form.clearSubmission() }
        }
        mailReads.update(visible,page:page,invoke:{ source in
            try await invoke(source,row:.null,readOnly:true)
        },revoke:{ await revoke(denied: false) })
    }

    private var originalData: [String:ComponentJSON] {
        mailSources == nil ? data : data.merging(mailReads.data) { _,new in new }
    }

    private var actionData: [String:ComponentJSON] {
        locationPicks.project(originalData,epoch:client.epoch)
    }

    private func locationGrant(_ source: ComponentJSON) -> PageLocationGrant? {
        guard let id = workspace.currentWorkspaceID, let host = workspace.files.board.host,
              let listing = originalData[source.fieldID], page?.sources.contains(source) == true else { return nil }
        return client.locationGrant(source,view:binding,listing:listing,workspace:id,host:host)
    }

    private var locationContext: PageLocationContext? {
        guard !isWidget, client.catalog?["fileLocationPicker"]?.intValue == 1,
              client.filesPage(binding) == nil else { return nil }
        return PageLocationContext(workspace:workspace,grant:locationGrant,picks:locationPicks) { grant,field,pick in
            guard online, !busy, !uncertain, waiting == nil, work == nil,
                  let source = page?.sources.first(where:{ $0.fieldID == grant.source }),
                  locationGrant(source) == grant, pick == nil || pick?.grant == grant else { return false }
            // A fresh selection can never consume a previous attachment or upload review.
            form.clearSubmission()
            locationPicks.set(pick,source:grant.source,field:field)
            return true
        }
    }

    private func clearLocationPicks() {
        guard !locationPicks.isEmpty else { return }
        locationPicks = PageLocationPicks()
        form.clearSubmission()
        selectionRead?.cancel()
        selectionRead = nil
        pendingReads = []
        filePreview = nil
        fileReceipt = nil
        contentPreview = nil
        if let fileSources, let page {
            let cleared = fileSources.clearingPickers(page.controls,fields:form.fields)
            for id in fileSources.changed(from:form.fields,to:cleared) {
                data[id] = nil
                offers[id] = nil
            }
            form.fields = cleared
        }
    }

    private var displayData: [String:ComponentJSON] {
        guard let inbox else { return actionData }
        var shown = actionData
        shown["inbox"] = inbox.labeled(data["inbox"])
        return shown
    }

    private func launch(_ operation: @escaping @MainActor () async -> Void) {
        // Claim the launch synchronously, before SwiftUI can deliver a second click.
        guard !busy, work == nil else { return }
        metPreview?.end()
        metPreview = nil
        work = Task {
            defer { work = nil }
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    private func open(_ target: String) {
        // The route may have changed since the user saw the link. Never carry
        // selections, staged documents or mail context to a replacement.
        guard !uncertain, waiting == nil, !busy, case .direct = route(target) else { return }
        if ProjectWidgetFocus.applies(binding,client:client) {
            guard online, let projectFocus, let page, page.content.text("target") == target,
                  projectFocus.stage(binding,page:page,client:client,device:workspace.deviceID),
                  navigate(target) else {
                projectFocus?.keepOnly(nil)
                message = L10n.text("Choose a compatible view in Area Settings.")
                return
            }
        } else if client.mailWidget(binding) != nil {
            launch {
                guard await client.confirmMailDestination(target,from:binding), navigate(target) else {
                    data = [:]
                    message = L10n.text("Choose a compatible view in Area Settings.")
                    return
                }
            }
        } else if !navigate(target) {
            message = L10n.text("This page changed. Reload to check access.")
        }
    }

    private var dayAction: ((ComponentJSON) -> Void)? {
        guard isWidget, let page, WidgetDaySelection.supports(page.content) else { return nil }
        return openDay
    }

    private func openDay(_ row: ComponentJSON) {
        guard let destination, let response = data["remaining"] else {
            message = L10n.text("Choose a compatible view in Area Settings.")
            return
        }
        launch {
            busy = true
            defer { busy = false }
            do {
                guard let selection = try await WidgetDaySelection.open(row,in:response,widget:binding,
                                                                         target:destination,client:client),
                      navigate(destination) else {
                    message = L10n.text("This record is no longer available. Reload to see the latest items.")
                    return
                }
                daySelection = selection
            } catch {
                guard !Task.isCancelled else { return }
                data = [:]
                offers = [:]
                message = L10n.text("This source is no longer available.")
                await client.refresh(force:true)
            }
        }
    }

    private func stopReading() {
        // Refresh may follow a committed write. Keep its independent receipt.
        locationPicks = PageLocationPicks()
        mailSources = nil
        mailReads.reset()
        selectionRead?.cancel()
        selectionRead = nil
        pendingReads = []
    }

    private func clearReceived(revoke:Bool = false) {
        if revoke { saveReceipt = nil }
        guard received != nil else { return }
        received = nil
        filePreview = nil
        form.fields = form.fields.updating("incoming",.string(""))
    }

    private var templateSource: IWorkTemplateSource? {
        guard let page else { return nil }
        return IWorkTemplateSource(page: page, binding: binding, client: client,
            online: online, reset: workspace.workspaceResetRevision,
            host: workspace.files.board.host, device: workspace.deviceID,
            paired: { target in workspace.state.devices.contains { $0.id == target } })
    }

    private func checkTemplateAccess(_ response: ComponentJSON) {
        guard let source = templateSource, let failure = AppleFailure(rawValue: response.text("appleFailure")),
              [.revoked, .unauthorized, .offline, .conflict].contains(failure) else { return }
        templateChoice.invalidate(source.field, form: &form)
    }

    private var templateControls: IWorkTemplateControls? {
        guard let source = templateSource else { return nil }
        return IWorkTemplateControls(source: source, choice: templateChoice) { row in
            guard !busy, work == nil, waiting == nil, !uncertain, templateSource == source,
                  templateChoice.select(row, source: source, form: &form) else { return }
            appleWrite = nil
        }
    }

    private var driveListing: ComponentDriveListing? {
        page.flatMap { client.driveListing($0,binding:binding) }
    }

    private func clearReceipt() {
        if binding.text("entry") == "carddav" {
            cardOffer = nil
            cardReceipt = nil
            form.clearSubmission()
        }
        fileReceipt = nil
        form.result = nil
        if driveListing != nil || nextcloudStorage != nil {
            nextcloudStage = nil
            form.clearSubmission()
            filePreview = nil
            fileCopy = nil
            contentPreview = nil
        }
    }

    private func clearDriveAccess() {
        nextcloudStage = nil
        serviceDraft = nil
        comparisonApproval = nil
        serviceLinks = nil
        drivePaging = ComponentDrivePaging()
        stopReading()
        work?.cancel()
        waiting = nil
        data = [:]
        offers = [:]
        fileReceipt = nil
        filePreview = nil
        fileCopy = nil
        contentPreview = nil
        form = ComponentActionForm()
        page = nil
        message = online ? L10n.text("Access expired. Reload the page.") :
            L10n.text("Could not reach the workspace host. Check the connection and reload.")
    }

    private func driveControls(_ page: ComponentPage) -> ComponentDriveControls? {
        guard let listing = driveListing else { return nil }
        return ComponentDriveControls(listing:listing,paging:drivePaging) { offered,direction in
            guard !busy, waiting == nil, !uncertain, work == nil, online, listing == driveListing,
                  let next = drivePaging.move(direction,on:offered,listing:listing,fields:form.fields,data:data)
            else { return }
            changeListing(listing,page:page,fields:next)
            launch { await refresh() }
        }
    }

    private func changeListing(_ listing: ComponentDriveListing, page: ComponentPage, fields: ComponentJSON) {
        stopReading()
        clearReceipt()
        // Discard row-scoped inputs even if the new listing happens to have
        // the same titles at the same indices. Keep independent page fields.
        var next = fields
        for node in page.controls where ["list","table"].contains(node.text("type")) {
            let id = node.text("source")
            if id == listing.remote || id == listing.local {
                next = ComponentPage.reset(node.items("children"),in:next,defaults:page.content["state"])
            }
        }
        data[listing.remote] = nil
        offers[listing.remote] = nil
        if let local = listing.local {
            data[local] = nil
            offers[local] = nil
        }
        form.fields = next
    }

    private func updateFields(_ proposed: ComponentJSON) {
        let previous = form.fields
        if isBlogger, proposed != previous {
            blogger.invalidate()
            form.clearSubmission()
            serviceLinks = nil
        }
        if proposed != previous { metPreview?.end(); metPreview = nil }
        var fields = inbox == nil ? proposed : InboxAccount.fields(proposed, after:previous)
        if inbox != nil && (InboxAccount.filters + ["cursor"]).contains(where:{ fields[$0] != previous[$0] }) {
            data["inbox"] = nil
            contentPreview = nil
            clearReceived()
            if fields["incoming"] != nil { fields = fields.updating("incoming",.string("")) }
        }
        if let page, let listing = driveListing, listing.changed(from:previous,to:fields) {
            let reset = drivePaging.reset(listing,fields:fields)
            changeListing(listing,page:page,fields:reset)
            if let key = listing.query, fields.text(key).isEmpty, !previous.text(key).isEmpty,
               online, waiting == nil, !uncertain {
                launch { await refresh() }
            }
            return
        }
        if let page, let storage = client.storageContext(binding),
           let folders = client.storageFolders(storage,page:page,binding:binding,fields:previous,data:data),
           fields[folders.field] != previous[folders.field] || folders.offset.map({ fields[$0] != previous[$0] }) == true {
            // A typed directory change must not leave the previous directory's
            // rows available to actions while waiting for Return or reload.
            data[folders.source] = nil
            offers[folders.source] = nil
            fileReceipt = nil
            if fields[folders.field] != previous[folders.field] {
                fields = folders.resetSelection(in:fields)
            }
        }
        if let cardAccess, let page {
            fields = cardAccess.editing(fields, previous: previous)
            if CardDAVPage.changesSearch(fields, from: previous) {
                data["search"] = nil
                offers["search"] = nil
                fields = cardAccess.editing(CardDAVPage.resetRow(fields, page: page), previous: previous)
                clearReceipt()
            } else if fields != previous {
                clearReceipt()
            }
        }
        metSelection?.edited(from: previous, to: fields)
        if fields != previous, appleWrite?.blockedAction != nil { appleWrite = nil }
        if fields != previous, isStripeView {
            form.clearSubmission()
            serviceLinks = nil
            fields = StripeNativeAccess.edit(fields,previous:previous)
        }
        let stagedResult = form.result
        if fields != previous, confluenceView {
            if previous["resource"] != fields["resource"] { confluenceBook = ConfluenceNotebook() }
            fields = ConfluenceAccess.edit(fields,previous:previous)
            form.clearSubmission()
            serviceLinks = nil
        }
        if fields != previous, !isWidget, LarkNativeAccess.origins[binding.text("entry")] != nil {
            form.clearSubmission()
            serviceLinks = nil
        }
        fields = ProjectRowSelection.edit(fields,previous:previous,binding:binding)
        if let page, inbox == nil, !isWidget, driveListing == nil, client.driveActions(binding) == nil {
            fields = PresentationContinuation.resetCursor(on: page, from: previous, to: fields)
        }
        form.fields = fields
        if let page {
            currentSources = PageReadBatch.current(currentSources, page: page, from: previous, to: fields)
        }
        if nextcloudStage != nil {
            if fields.updating("name",previous["name"]).updating("page",previous["page"]) == previous {
                form.result = stagedResult
            } else { nextcloudStage = nil }
        }
        guard mailSources == nil, let page, let fileSources else { return }
        let changed = fileSources.changed(from:previous,to:fields)
        guard !changed.isEmpty else { return }
        // Remove the old rows synchronously, including record references.
        // Cancellation is checked after each await, even for A → B → A.
        selectionRead?.cancel()
        fileReceipt = nil
        filePreview = nil
        fileCopy = nil
        contentPreview = nil
        message = nil
        highlight = nil
        for id in changed { data[id] = nil; offers[id] = nil }
        currentSources.subtract(changed)
        pendingReads.formUnion(changed)
        let ids = pendingReads
        selectionRead = Task {
            defer {
                if !Task.isCancelled { selectionRead = nil; pendingReads = [] }
            }
            do {
                let batch = try await PageReadBatch.load(page,fields:fields,files:fileSources,only:ids,accountBound:accountBound,
                    invoke:{ source in
                        let input = try ComponentPage.parameters(source,state:fields,row:.null)
                        return try await invoke(source,row:.null,readOnly:true,readInput:input)
                    }, accept:process, purge:{ _ in form.result = nil })
                try Task.checkCancellation()
                currentSources.formUnion(PageReadBatch.current(batch.completed, page: page, from: fields, to: form.fields))
                data.merge(batch.data) { _,new in new }
                offers.merge(batch.offers) { _,new in new }
                if !batch.failures.isEmpty && !uncertain { message = batch.failures.joined(separator:"\n") }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                if case let ServerError.response(status,_) = error, [401,403,404].contains(status) {
                    selectionRead = nil
                    await revoke(denied: status == 403)
                    return
                }
                message = operationError(error)
            }
        }
    }

    private func refresh(cardSave: CardDAVPage.Receipt? = nil) async {
        guard !busy, !(isMetric || isRSS || isArtWidget) || canRead else { return }
        let stripeLocation = stripeFocus?.take(binding)
        let xeroLocation = xeroFocus?.take(binding)
        let projectLocation = projectFocus?.take(binding)
        let shopLocation = shopFocus?.take(binding)
        let hubSpotLocation = hubSpotFocus?.take(binding)
        let requests = [projectLocation != nil, shopLocation != nil, xeroLocation != nil,
                        stripeLocation != nil, hubSpotLocation != nil].filter { $0 }.count
        guard requests <= 1 else { return }
        if requests == 1 {
            // A late navigation must not reset an existing form or its approval.
            guard page == nil, form.fields == .object([:]), form.edited.isEmpty,
                  form.actionID == nil, form.result == nil, waiting == nil, !uncertain else { return }
        }
        if isBlogger { blogger.invalidate(); form.clearSubmission() }
        if confluenceView || isShopView || isXeroView || isStripeView || isHubSpotView { form.clearSubmission(); serviceLinks = nil }
        ProjectRowSelection.reset(&form,binding:binding)
        if !isWidget, LarkNativeAccess.origins[binding.text("entry")] != nil { form.clearSubmission() }
        if binding.text("entry") == "carddav" {
            clearReceipt()
            cardReceipt = cardSave
        }
        if isMetric { clearMetric() }
        if nextcloudStorage != nil, nextcloudStage != nil { clearReceipt() }
        if isArtWidget || client.mailWidget(binding) != nil { data = [:] }
        clearReceived()
        stopReading()
        busy = true
        currentSources = []
        let notice = pendingSelection
        let day = daySelection?.view == binding ? daySelection : nil
        if day != nil { daySelection = nil }
        defer {
            if let notice, pendingSelection == notice { client.noticeSelection = nil }
            busy = false
        }
        do {
            let result = try await client.pageRequest("page", binding: binding)
            let item = client.installations.first { $0.fieldID == binding.text("installation") }
            let loaded = try ComponentPage(result["page"] ?? .null, assets: result["assets"]?.objectValue ?? [:],
                                           tables: item?["locales"]?.objectValue ?? [:], preferences: client.componentPreferences)
            try Task.checkCancellation()
            if isStripeView, !StripeNativeAccess.accepts(loaded) {
                throw ComponentPage.Invalid.unsupported
            }
            if isShopView, !ShopNativeAccess.accepts(loaded) {
                throw ComponentPage.Invalid.unsupported
            }
            if isHubSpotView, !HubSpotNativeAccess.accepts(loaded) { throw ComponentPage.Invalid.unsupported }
            guard inbox == nil || InboxAccount.accepts(loaded) else { throw ComponentPage.Invalid.unsupported }
            if confluenceView, !loaded.sources.isEmpty || loaded.editor != nil || !loaded.rendersResult {
                throw ComponentPage.Invalid.unsupported
            }
            if isArtWidget {
                guard canRead else { throw CancellationError() }
                guard ArtWidget.accepts(loaded.content) else { throw ComponentPage.Invalid.unsupported }
            }
            if isXeroView, !XeroNativeAccess.accepts(loaded) { throw ComponentPage.Invalid.unsupported }
            let files = PageFileSources(loaded) { client.nativeDocumentExecution($0,page:binding) }
            if let editor = loaded.editor {
                guard (editor.keys + [editor.show]).allSatisfy({ binding["configuration"]?[$0] == nil })
                else { throw ComponentPage.Invalid.unsupported }
            }
            if let serviceDraft, !serviceDraft.current(client,binding:binding,page:loaded,online:online) {
                discardPage()
            }
            fileSources = files
            let opening = page == nil ? continuedMail : nil
            if let continuedMail {
                guard continuedMail.current(client), client.canContinueMail(loaded,view:binding) else {
                    throw ComponentPage.Invalid.unsupported
                }
            }
            if let hubSpotLocation {
                var initial = ComponentActionForm()
                initial.fields = loaded.content["state"] ?? .object([:])
                guard projectLocation == nil, shopLocation == nil,
                      hubSpotLocation.prefill(&initial,view:binding,page:loaded,client:client,device:workspace.deviceID,
                                              connection:workspace.connectionRevision,online:online) else {
                    message = L10n.text("Choose a compatible view in Area Settings.")
                    return
                }
                form = initial
            } else if let shopLocation {
                var initial = ComponentActionForm()
                initial.fields = loaded.content["state"] ?? .object([:])
                guard isShopView, projectLocation == nil,
                      shopLocation.prefill(&initial,view:binding,page:loaded,client:client,device:workspace.deviceID,
                                           connection:workspace.connectionRevision,online:online) else {
                    message = L10n.text("Choose a compatible view in Area Settings.")
                    return
                }
                form = initial
            } else if let stripeLocation {
                guard isStripeView, stripeLocation.prefill(&form,view:binding,page:loaded,client:client,
                      device:workspace.deviceID,connection:workspace.connectionRevision,online:online) else {
                    message = L10n.text("Choose a compatible view in Area Settings.")
                    return
                }
            } else if let xeroLocation {
                guard isXeroView, xeroLocation.prefill(&form,view:binding,page:loaded,client:client,
                    device:workspace.deviceID,connection:workspace.connectionRevision,online:online) else {
                    message = L10n.text("Choose a compatible view in Area Settings.")
                    return
                }
            } else if let projectLocation {
                var initial = ComponentActionForm()
                initial.fields = loaded.content["state"] ?? .object([:])
                guard binding["configuration"]?.objectValue?.isEmpty != false,
                      projectLocation.prefill(&initial,view:binding,page:loaded,client:client,
                                              device:workspace.deviceID,online:online) else {
                    message = L10n.text("Choose a compatible view in Area Settings.")
                    return
                }
                form = initial
            } else if page == nil {
                form.fields = loaded.content["state"] ?? .object([:])
                for (key, value) in binding["configuration"]?.objectValue ?? [:] {
                    form.fields = form.fields.updating(key, value)
                }
            } else {
                let cleared = files.clearingPickers(loaded.controls,fields:form.fields)
                for id in files.changed(from:form.fields,to:cleared) { data[id] = nil; offers[id] = nil }
                form.fields = cleared
            }
            if isXeroView, page == nil, xeroLocation == nil {
                form.fields = XeroNativePeriod.month(loaded.content["state"] ?? .object([:]))
            }
            let cards = cardAccess
            if let cards { form.fields = cards.editing(form.fields, previous: form.fields) }
            let initialLoad = page == nil
            page = loaded
            // Health dataSources authorize the explicit native review only.
            // Render the package instructions without ever autoloading records.
            if isHealthReview { data = [:]; message = nil; return }
            if initialLoad, let source = templateSource {
                // Neither package defaults nor binding configuration can supply an ID.
                templateChoice.invalidate(source.field, form: &form)
            }
            if !uncertain { message = nil }
            if isRSS {
                let reader = try RSSReader(client:client,binding:binding,page:loaded)
                let snapshot = try await reader.load { name, input in
                    guard let source = loaded.sources.first(where:{ $0.fieldID == name }) else { throw ComponentPage.Invalid.unsupported }
                    let result = try await invoke(source,row:.null,readOnly:true,readInput:input)
                    guard result.text("status") != "denied" else {
                        throw ServerError.response(status:403,message:L10n.text("Permission denied."))
                    }
                    guard result.text("status") == "ok", let data = result["data"] else { throw ServerError.invalidResponse }
                    return data
                }
                guard canRead, client.rssConnector(for:binding) == reader.connector else { throw CancellationError() }
                rss = snapshot
                return
            }
            // Keep the native View and its action/approval pipeline. Its initial
            // all-items page may not contain the widget's current reading row.
            if let notice, notice.readingRevision != nil, initialLoad {
                guard loaded.sources.count == 1, loaded.sources.first?.text("operation") == notice.operation else {
                    throw ComponentPage.Invalid.unsupported
                }
                form.fields = form.fields.updating("stage", .string("reading"))
                    .updating("page", .number(1)).updating("search", .string(""))
            }
            let target = notice.flatMap { selection in
                loaded.sources.first { $0.text("operation") == selection.operation }?.fieldID
            }
            standaloneWriter = inbox == nil ? client.standaloneWriter(loaded,binding:binding) : nil
            let account = inbox ?? standaloneWriter
            let sources = account.map { InboxSources(page:loaded,account:$0) }
            // The primary grant is resolved first. A denial may close the
            // editor before any dependent reads are scheduled.
            let listing = driveListing
            let actions = client.driveActions(binding)
            if client.isNextcloudFiles(binding), nextcloudStorage == nil {
                throw ServerError.response(status:403,message:L10n.text("Permission denied."))
            }
            if actions?.canBrowse == false { throw ServerError.response(status:403,message:L10n.text("Permission denied.")) }
            let generation = drivePaging.generation
            let draft = ComponentServiceDraft(client,binding:binding,page:loaded)
            let requestedFields = form.fields
            var batch = try await PageReadBatch.load(loaded, fields: requestedFields, files:files,
                only:cards?.sources ?? sources?.initial(on:loaded,fields:form.fields,continuing:opening != nil)
                    ?? client.storageSources(loaded,binding:binding),
                drive:listing, driveActions:actions, accountBound:accountBound, invoke: { source in
                let first = try await invoke(source,row:.null,readOnly:true)
                if account != nil, source.fieldID == "inbox", first["data"]?.text("status") == "restricted" {
                    form.purge(source.fieldID,on:loaded,inbox:true)
                    contentPreview = nil
                    data[source.fieldID] = nil
                }
                guard let notice, source.fieldID == target, first.text("status") == "ok",
                      let result = first["data"], let pinned = try notice.lookup(source, fields:form.fields, result:result)
                else { return first }
                try Task.checkCancellation()
                // Keep the focused response and its own reference indices together.
                return try await invoke(source,row:.null,readOnly:true,readInput:pinned)
            }, accept: process, purge: { id in
                data[id] = nil
                offers[id] = nil
                form.purge(id,on:loaded,inbox:account != nil)
                if let listing, id == listing.remote || id == listing.local { clearReceipt() }
                if inbox != nil && ["inbox","filelist"].contains(id) { clearReceived(revoke:true) }
                if inbox != nil && id == "inbox" { contentPreview = nil }
            })
            try Task.checkCancellation()
            if let listing {
                guard online, driveListing == listing, drivePaging.generation == generation else { return }
                if !drivePaging.current(listing,fields:form.fields,data:batch.data) {
                    let first = drivePaging.reset(listing,fields:form.fields)
                    changeListing(listing,page:loaded,fields:first)
                    message = L10n.text("This record is no longer available. Reload to see the latest items.")
                    return
                }
                if !listing.validate(&batch,fields:form.fields) {
                    clearReceipt()
                    if batch.data[listing.remote]?.text("status") == "restricted" {
                        form.fields = drivePaging.reset(listing,fields:form.fields)
                    }
                }
            }
            if isArtWidget {
                guard canRead else { return }
                if let snapshot = batch.data["saved"], !ArtWidget.acceptsSnapshot(snapshot) {
                    throw ServerError.invalidResponse
                }
            }
            if isMetric && !canRead { return }
            if let git = gitPage(loaded,data:batch.data) {
                form.fields = git.refreshed(from:gitPage(loaded,data:data),page:loaded,fields:form.fields)
            }
            if let opening {
                guard opening.current(client), let fields = opening.opening(loaded,state:form.fields,data:batch.data) else {
                    page = nil
                    form = ComponentActionForm()
                    message = L10n.text("Choose the sending account with the same full email address.")
                    return
                }
                form.fields = fields
            }
            guard !draftExpired, draft?.current(client,binding:binding,page:loaded,online:online) != false else {
                discardPage()
                return
            }
            serviceDraft = draft
            currentSources = PageReadBatch.current(batch.completed, page: loaded, from: requestedFields, to: form.fields)
            data = batch.data
            if opening != nil, let identity = data.removeValue(forKey:"identities") {
                // Reuse the exact identity verified above. A second read can rotate its token.
                mailReads.seedReplyIdentity(identity)
            }
            if let sources {
                if let value = data["inbox"], !["ok","empty","partial"].contains(value.text("status")) {
                    data["inbox"] = value.updating("items",.array([])).updating("next",nil)
                    clearReceived(revoke:true)
                    form.result = nil
                    contentPreview = nil
                }
                mailSources = sources
                updateMailReads()
            }
            offers = account == nil && !isArtWidget ? batch.offers : [:]
            highlight = nil
            if let notice, pendingSelection == notice {
                if let target, let result = data[target], notice.matches(result) {
                    highlight = (target,notice.record)
                } else if !uncertain {
                    message = L10n.text("This record is no longer available. Reload to see the latest items.")
                }
            }
            if let day, notice == nil {
                if day.matches(batch,page:loaded,client:client) {
                    highlight = ("today",day.id)
                } else {
                    message = L10n.text("This record is no longer available. Reload to see the latest items.")
                }
            }
            if !uncertain && (!batch.failures.isEmpty || data.values.contains(where: { $0.flag("partial") })) {
                let listPartial = data["pulls"]?.flag("partial") == true && githubPulls(loaded)?.independent == true
                    ? loaded.copy.message("ui.status.listPartial") : nil
                let summary = data.isEmpty ? (page?.errorMessage ?? L10n.text("Could not load data.")) :
                    (listPartial ?? L10n.text("Some results are incomplete."))
                message = ([summary]+batch.failures).joined(separator:"\n")
            }
        } catch {
            guard !Task.isCancelled else { return }
            if case let ServerError.response(status,_) = error, [401,403,404].contains(status) { await revoke(denied: status == 403); return }
            if error is CancellationError { return }
            if isRSS { rss = nil; contentPreview = nil }
            if driveListing != nil { data = [:]; offers = [:]; clearReceipt() }
            if client.serviceDocuments(binding) != nil || nextcloudStorage != nil { clearDriveAccess() }
            if inbox != nil {
                data = [:]
                form.result = nil
                contentPreview = nil
            }
            message = [page?.errorMessage, operationError(error)]
                .compactMap { $0 }.joined(separator: "\n")
        }
    }

    private func revoke(denied: Bool) async {
        discardPage(denied: denied)
        await client.refresh(force:true)
    }

    private func discardPage(denied: Bool = false) {
        if isBlogger { blogger = BloggerEditor() }
        nextcloudStage = nil
        serviceDraft = nil
        cardOffer = nil
        cardReceipt = nil
        serviceLinks = nil
        comparisonApproval = nil
        fileSources = nil
        highlight = nil
        templateChoice = IWorkTemplateChoice()
        drivePaging = ComponentDrivePaging()
        review = nil
        clearReceived(revoke:true)
        stopReading()
        fileReceipt = nil
        filePreview = nil
        fileCopy = nil
        contentPreview = nil
        data = [:]
        offers = [:]
        form = ComponentActionForm()
        appleWrite = nil
        standaloneWriter = nil
        rss = nil
        page = nil
        waiting = nil
        if denied {
            message = L10n.text("Permission denied.")
        } else if !online {
            message = L10n.text("Could not reach the workspace host. Check the connection and reload.")
        } else {
            message = L10n.text("The page or access changed. Reload to check the current status.")
        }
    }

    // Only called for a negative decision from this sheet or the matching
    // paired pickup. A policy refusal during invoke/allow still revokes.
    private func rejectServiceAction(_ response: ComponentJSON) -> Bool {
        guard let page, let serviceDraft,
              serviceDraft.rejecting(response,client:client,binding:binding,page:page,online:online,
                                     form:&form,data:&data) else { return false }
        if isBlogger { blogger.invalidate() }
        stopReading()
        clearReceived(revoke:true)
        comparisonApproval = nil
        serviceLinks = nil
        offers = [:]
        fileReceipt = nil
        filePreview = nil
        fileCopy = nil
        contentPreview = nil
        appleWrite = nil
        highlight = nil
        waiting = nil
        message = L10n.text("Permission denied.")
        return true
    }

    private func invoke(_ action: ComponentJSON, row: ComponentJSON, readOnly: Bool,
                        readInput: ComponentJSON? = nil) async throws -> ComponentJSON {
        if isStripeView || client.nativeHostOperation(action,page:binding)?["execution"]?["profile"]?.fieldID == "stripe" {
            guard isStripeView, !readOnly, row == .null, let page, page.action(action.fieldID) == action,
                  stripeAccess(page)?.allowed.contains(action.fieldID) == true else { throw ComponentPage.Invalid.unsupported }
        }
        // Website reports require an explicit native read, including when a
        // presentation declares a dataSource for the paired report sheet.
        if let profile = client.nativeHostOperation(action,page:binding)?["execution"]?["profile"]?.fieldID,
           AnalyticsNativeSource(rawValue:profile) != nil { throw ComponentPage.Invalid.unsupported }
        if readOnly, !isWidget,
           client.nativeHostOperation(action,page:binding)?["execution"]?["profile"]?.fieldID == "confluence" {
            throw ComponentPage.Invalid.unsupported
        }
        // A generic layout may never obtain Mastodon previews, populate a
        // composer from remote data, or submit a post on another surface.
        guard client.nativeHostOperation(action,page:binding)?["execution"]?["profile"]?.fieldID != "mastodon"
        else { throw ComponentPage.Invalid.unsupported }
        var values = actionData
        if !readOnly, let page, let pulls = githubPulls(page) {
            guard online, pulls.allows(action.fieldID), action == page.action(action.fieldID),
                  values["pulls"]?.items("items").contains(row) == true,
                  form.fields["resource"] == binding["configuration"]?["resource"] else {
                throw ComponentPage.Invalid.missingValue
            }
        }
        // A received attachment can be previewed without listing the host's
        // files. Obtain the output directory only on the user's Save command.
        if !readOnly, inbox != nil, InboxAttachmentAction.save.matches(action) {
            guard let source = mailSources?.directory, let received,
                  received.selected(form.fields,row:row) != nil,
                  displayData["inbox"]?.items("items").contains(row) == true
            else { throw ComponentPage.Invalid.missingValue }
            if values["filelist"] == nil {
                guard !visibleMailSources.contains("filelist") else { throw ComponentPage.Invalid.missingValue }
                let submitted = form.fields
                let response = try await invoke(source,row:.null,readOnly:true)
                try Task.checkCancellation()
                guard form.fields == submitted, self.received?.epoch == client.epoch,
                      self.received?.selected(submitted,row:row) != nil else { throw CancellationError() }
                guard response.text("status") == "ok", let directory = response["data"]?["directory"]?.stringValue,
                      directory.utf8.count == 64 else { throw ComponentPage.Invalid.missingValue }
                values["filelist"] = .object(["directory":.string(directory)])
            }
        }
        let cloud = nextcloudStorage
        if client.isNextcloudFiles(binding) {
            guard online, let files = cloud?.nextcloud, files.accepts(action,readOnly:readOnly),
                  files.permits(action.fieldID,row:row,listing:values["browse"],fields:form.fields),
                  readOnly || action == page?.action(action.fieldID)
            else { throw ComponentPage.Invalid.unsupported }
        }
        if client.privateBitmap(action,page:binding) != nil {
            guard !readOnly, online, action == page?.action(action.fieldID),
                  client.storageRead(action,page:binding) else { throw ComponentPage.Invalid.unsupported }
        }
        if action.text("operation") == "previewfile", client.isDrivePreview(action,page:binding) {
            guard let storage = client.storageContext(binding),
                  storage.canPreviewWebDAV(row,listing:values["browse"],fields:form.fields) else {
                throw ComponentPage.Invalid.missingValue
            }
        }
        let previousCardResult = binding.text("entry") == "carddav" ? form.result : nil
        var input: ComponentJSON
        let driveActions = client.driveActions(binding)
        let documents = client.serviceDocuments(binding)
        if readOnly {
            guard documents?.permitsSource(action) != false else { throw ComponentPage.Invalid.unsupported }
            guard driveActions?.permitsSource(action) != false else { throw ComponentPage.Invalid.unsupported }
            input = try readInput ?? ComponentPage.parameters(action,state:form.fields,row:row)
        } else if isRSS {
            guard let rss, canRead, rss.reader.connector == client.rssConnector(for:binding) else { throw CancellationError() }
            input = try rss.input(action.fieldID,selection:row)
            // Keep the standard pending approval and H4 flow. Never evaluate
            // external text or record values as declarative input expressions.
            _ = try form.begin(action.updating("input",nil),row:row,data:[:])
        } else if let documents, let page {
            guard online else { throw CancellationError() }
            input = try documents.request(action,row:row,data:values,page:page,form:&form)
        } else if let driveActions, let page {
            input = try driveActions.request(action,row:row,data:values,page:page,form:&form)
        } else {
            input = try form.begin(action,row:row,data:values,page:page)
        }
        if let cards = cardAccess {
            guard let page, readOnly ? page.sources.contains(action) : page.action(action.fieldID) == action,
                  readOnly || serviceDraft?.current(client, binding: binding, page: page, online: online) == true,
                  cards.permits(action, input: input, readOnly: readOnly, row: row,
                                listing: values["search"], prior: previousCardResult)
            else { throw ComponentPage.Invalid.unsupported }
        }
        if let cloud {
            switch action.fieldID {
            case "download","versions","previewfile":
                guard input.text("path").utf8.elementsEqual(row.text("path").utf8), input["etag"] == row["etag"]
                else { throw ComponentPage.Invalid.missingValue }
            case "preview","save":
                guard let stage = nextcloudStage, row == .null else { throw ComponentPage.Invalid.missingValue }
                input = try stage.request(action,input:input,storage:cloud,epoch:client.epoch,fields:form.fields,data:values)
                if action.fieldID == "save" { nextcloudStage = nil }
            default: break
            }
        }
        if let route = InboxAttachmentAction(rawValue:action.text("operation")),
           inbox != nil || client.nativeHostOperation(action,page:binding)?["execution"]?["capability"] == .string("service") {
            guard !readOnly, route.matches(action), let inbox, inbox.operations.contains(route.rawValue),
                  let op = client.nativeHostOperation(action,page:binding), route.accepts(op,profile:binding.text("entry")),
                  displayData["inbox"]?.items("items").contains(row) == true else { throw ComponentPage.Invalid.unsupported }
            if route != .list {
                guard let received else { throw ComponentPage.Invalid.missingValue }
                input = try received.request(input,for:route,fields:form.fields,row:row,binding:binding,epoch:client.epoch)
            }
        }
        if let source = templateSource {
            switch action.text("operation") {
            case "create":
                guard action.fieldID == "create", templateChoice.permits(input, source: source) else {
                    throw ComponentPage.Invalid.missingValue
                }
            case "templates":
                guard !readOnly, action.fieldID == "templates", source.browse else {
                    throw ComponentPage.Invalid.unsupported
                }
            default: break
            }
        }
        let fileAction = client.nativeFileAction(action,page:binding)
        let transfer = fileAction == "read" && input.flag("transfer")
        let interactive = fileAction == "preview" || transfer || client.isDrivePreview(action,page:binding) ||
            (action.text("operation") == "download" && client.storageRead(action,page:binding))
        guard !readOnly || (!interactive && !client.nativeContentAction(action,page:binding))
        else { throw ComponentPage.Invalid.unsupported }
        let epoch = client.epoch, host = workspace.files.board.host, device = workspace.deviceID
        let selected: ComponentJSON?
        if transfer, client.copyOperation(action,page:binding) {
            guard let page else { throw CancellationError() }
            selected = try ComponentFileCopy.selected(action,page:page,fields:form.fields,data:data) {
                client.nativeFileAction($0,page:binding) == "list"
            }
            guard selected?["handle"] == input["handle"], host != nil, device != nil else { throw ComponentPage.Invalid.missingValue }
        } else { selected = nil }
        let requestID = UUID()
        let response = try await client.pageRequest("invoke", binding: binding, fields: [
            "operation": .string(action.text("operation")),
            "input": input, "source": .string(action.fieldID),
            "requestID": .string(requestID.uuidString), "readOnly": .bool(readOnly)
        ])
        if readOnly, isWidget, ["cached", "today"].contains(action.text("operation")) {
            try Task.checkCancellation()
            widgetTiming = WidgetCacheTiming(response)
        }
        if response.text("status") == "waiting" {
            guard PageReviewBookmarks.matches(response, requestID: .string(requestID.uuidString),
                                             operation: action.text("operation"), readOnly: readOnly)
            else { throw ServerError.invalidResponse }
        }
        if let cloud, let files = cloud.nextcloud {
            guard online, client.epoch == epoch, nextcloudStorage == cloud else { throw CancellationError() }
            if readOnly, let value = response["data"] {
                guard value["preview"] == nil, value["file"] == nil else { throw ServerError.invalidResponse }
                return response.updating("data",files.projection(value,source:action.fieldID))
            }
        }
        if !readOnly, binding.text("entry") == "carddav" {
            cardOffer = CardDAVOffer(workspace: workspace, client: client, binding: binding, action: action,
                                     row: row, input: input, request: requestID, pending: response)
        }
        if let documents {
            guard online, client.serviceDocuments(binding) == documents else { throw CancellationError() }
            if response["data"]?["preview"] != nil && !client.isDrivePreview(action,page:binding) {
                throw ServerError.invalidResponse
            }
            // Restrict both the initial list and any focused follow-up before
            // directory handles become available to page expressions.
            if readOnly, let value = response["data"] {
                return response.updating("data",documents.projection(value,source:action.fieldID))
            }
        }
        guard transfer, response.text("status") == "ok", let fileAction, let value = response["data"] else {
            return response
        }
        // Never make pixels, private text or a transfer continuation available
        // to declarative $result expressions, clipboard controls or a second action.
        guard client.epoch == epoch, client.bindings.contains(binding), form.fields == form.submittedFields,
              workspace.isConnected, workspace.connectionError == nil, !workspace.hasPendingTransition,
              host == workspace.files.board.host, device == workspace.deviceID else { throw CancellationError() }
        if let selected, let host, let device {
            fileCopy = try ComponentFileCopy(value,selected:selected,epoch:epoch,host:host,device:device)
            return response.updating("data",nil)
        }
        do { filePreview = try ComponentFilePreview(value,action:fileAction,epoch:epoch) }
        catch {
            throw ServerError.response(status:400,message:L10n.text("File preview unavailable. Reload and try again."))
        }
        return response.updating("data",value.updating("preview",nil).updating("transfer",nil))
    }

    private var completedAppleWrite: String? { appleWrite?.blockedAction }

    private func rememberAppleWrite() {
        guard let id = form.actionID, let action = page?.action(id),
              let operation = client.nativeHostOperation(action,page:binding) else { return }
        appleWrite = AppleWriteReceipt(form,operation:operation,confirmed:true)
    }

    private func hubSpotReceipt(_ page: ComponentPage) -> HubSpotNativeSelection? {
        HubSpotNativeSelection.current(form,client:client,binding:binding,page:page,lease:serviceDraft,online:online)
    }

    @ViewBuilder private func hubSpotPanel(_ page: ComponentPage) -> some View {
        let language = page.copy.controlLanguage
        if let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
           let access = HubSpotNativeAccess(client,binding:binding,page:page) {
            let previous = form
            let selection = hubSpotReceipt(page)
            HubSpotNativePanel(access:access,selection:selection,language:language) { read in
                guard !uncertain, !busy, waiting == nil, online, access.allowed.contains(read.name),
                      read.portal == access.portal, let action = page.action(read.name),
                      let prepared = read.prepare(action) else { return }
                launch {
                    guard lease == serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                          access == HubSpotNativeAccess(client,binding:binding,page:page),
                          previous.fields == form.fields, previous.submittedRow == form.submittedRow,
                          previous.result == form.result, previous.result == nil || hubSpotReceipt(page) != nil
                    else { return }
                    serviceLinks = nil
                    await apply { try await invoke(prepared.action,row:prepared.row,readOnly:false) }
                }
            }
            .disabled(busy || waiting != nil || work != nil || uncertain)
            .id(previous.submittedRow?.text("_selection"))
            .task(id:previous.result?.text("asOf")) {
                guard previous.result != nil else { return }
                if let deadline = selection?.deadline {
                    do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
                }
                guard !Task.isCancelled, previous.submittedRow == form.submittedRow, previous.result == form.result else { return }
                form.clearSubmission()
                serviceLinks = nil
                message = L10n.text("Results expired. Run a new query.", id: "dashboard.expired", language: language)
            }
        } else if !busy {
            Text(L10n.text("Check administrator approval, reconnect HubSpot and choose one authorized portal in Area Settings.",
                id: "dashboard.hubspotAccess", language: language))
                .foregroundStyle(DesktopSecondary())
        }
    }

    private func readSummary(_ page: ComponentPage) -> ServiceReadSummary? {
        guard let id = form.actionID, cardReceipt == nil, let action = page.action(id),
              let result = form.result, form.submittedFields == form.fields,
              page.controls.contains(where: {
                  $0.text("type") == "result" && $0.text("action") == id &&
                  $0.text("itemsKey") == "items" && $0["visibleWhen"] == nil
              }), let operation = client.nativeHostOperation(action,page:binding) else { return nil }
        return ExternalServiceState.notice(result,for:operation)
    }

    private func displayedResult(_ page: ComponentPage) -> ComponentJSON? {
        if isHubSpotView { return hubSpotReceipt(page)?.result }
        if confluenceView {
            guard let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                  let response = ConfluenceSelection(form),
                  ConfluenceAccess(client,binding:binding,page:page,fields:form.fields)?.allowed.contains(response.operation) == true
            else { return nil }
            return response.displayed
        }
        return form.actionID == "thread" ? inbox?.labeled(form.result) ?? form.result : form.result
    }

    @ViewBuilder private func confluencePanel(_ page: ComponentPage) -> some View {
        if let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
           let access = ConfluenceAccess(client,binding:binding,page:page,fields:form.fields) {
            if uncertain {
                let language = page.copy.controlLanguage
                Text(L10n.text("Check drafts, versions and publication status in Confluence. Review again after resuming.",
                    id: "dashboard.confluenceCheck", language: language))
                Button(L10n.text("I checked Confluence. Resume editing", id: "dashboard.confluenceResume", language: language)) {
                    guard lease == serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                          !busy, work == nil, waiting == nil else { return }
                    form.clearSubmission()
                    serviceLinks = nil
                    message = nil
                    uncertain = false
                }
            }
            let previous = form
            let book = Binding<ConfluenceNotebook>(get:{
                confluenceBook.access == access ? confluenceBook : ConfluenceNotebook(access:access)
            },set:{ updated in
                guard updated.access == access, !busy, waiting == nil, !uncertain, work == nil,
                      lease == serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                      ConfluenceSelection(form)?.deadline == nil,
                      access == ConfluenceAccess(client,binding:binding,page:page,fields:form.fields) else { return }
                confluenceBook = updated
            })
            ConfluencePanel(access:access,selection:ConfluenceSelection(form),language: page.copy.controlLanguage,
                            book:book,perform:{ request in
                performConfluence(request,from:previous,lease:lease,access:access)
            },dismiss:{
                if previous.submittedRow == form.submittedRow, form.actionID == "review" {
                    form.clearSubmission()
                    serviceLinks = nil
                }
            })
            .id(access.resource)
            .disabled(busy || waiting != nil || work != nil || uncertain)
        } else if !form.fields.text("resource").isEmpty {
            Text(L10n.text("Check the connection and the root authorized for this account.",
                id: "dashboard.confluenceAccess", language: page.copy.controlLanguage)).foregroundStyle(DesktopSecondary())
        }
    }

    private func performConfluence(_ request: ConfluenceRequest, from previous: ComponentActionForm,
                                    lease: ComponentServiceDraft, access: ConfluenceAccess) {
        guard !uncertain, !busy, waiting == nil, online, let page, access.allowed.contains(request.operation),
              let action = page.action(request.operation), let prepared = request.prepare(action,fields:previous.fields)
        else { return }
        launch {
            guard lease == serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                  access == ConfluenceAccess(client,binding:binding,page:page,fields:form.fields),
                  previous.actionID == form.actionID, previous.fields == form.fields,
                  previous.submittedRow == form.submittedRow, previous.result == form.result else { return }
            if !ConfluenceAccess.reads.contains(request.operation) {
                let book = confluenceBook
                guard book.access == access, access.allowed.contains("review"), access.allowed.contains(book.mode),
                      book.target == request.input.text("id"), book.draft.ready(book.mode) else { return }
                if request.operation == "review" {
                    guard request.input.text("mode") == book.mode else { return }
                } else {
                    guard book.mode == request.operation, let reviewed = ConfluenceSelection(form),
                          reviewed.write(book.draft) == request else { return }
                }
            }
            serviceLinks = nil
            await apply { try await invoke(prepared.action,row:prepared.row,readOnly:false) }
        }
    }

    @ViewBuilder private func shopPanel(_ page: ComponentPage) -> some View {
        let language = page.copy.controlLanguage
        if let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
           let access = ShopNativeAccess(client,binding:binding,page:page) {
            let previous = form
            let selection = ShopNativeSelection(previous,shop:access.shop)
            ShopNativePanel(access:access,selection:selection,fields:previous.fields,language:language) { read in
                guard !uncertain, !busy, waiting == nil, online, access.allowed.contains(read.name),
                      read.input.text("resource") == access.shop, let action = page.action(read.name),
                      let prepared = read.prepare(action) else { return }
                launch {
                    guard lease == serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                          access == ShopNativeAccess(client,binding:binding,page:page),
                          previous.actionID == form.actionID, previous.fields == form.fields,
                          previous.submittedRow == form.submittedRow, previous.result == form.result else { return }
                    await apply { try await invoke(prepared.action,row:prepared.row,readOnly:false) }
                }
            }
            .disabled(busy || waiting != nil || work != nil || uncertain)
        } else if !busy {
            Text(L10n.text("Reconnect the shop and enable reads in Area Settings, then reload.",
                id: "dashboard.shopAccess", language: language))
                .foregroundStyle(DesktopSecondary())
        }
    }

    @ViewBuilder private func larkPanel(_ page: ComponentPage) -> some View {
        if let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
           let access = LarkNativeAccess(client,binding:binding,page:page,fields:form.fields),
           let selection = LarkSelection(form,source:access.source), access.allowed.contains(selection.operation) {
            let previous = form
            LarkNativePanel(access:access,selection:selection,language: page.copy.controlLanguage) { request in
                performLarkAction(request,from:previous,lease:lease,access:access)
            }
            .id(selection.input.text("_selection") + selection.result.text("asOf"))
            .disabled(busy || waiting != nil || work != nil || uncertain)
        }
    }

    private func performLarkAction(_ request: LarkRequest, from previous: ComponentActionForm,
                                   lease: ComponentServiceDraft, access: LarkNativeAccess) {
        guard !uncertain, !busy, waiting == nil, online, let page,
              access.allowed.contains(request.operation), request.input.text("resource") == access.resource,
              let action = page.action(request.operation), let prepared = request.prepare(action,fields:previous.fields)
        else { return }
        launch {
            guard lease == serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                  access == LarkNativeAccess(client,binding:binding,page:page,fields:form.fields),
                  previous.actionID == form.actionID, previous.fields == form.fields,
                  previous.submittedRow == form.submittedRow, previous.result == form.result,
                  let old = form.actionID, access.allowed.contains(old) else { return }
            await apply { try await invoke(prepared.action,row:prepared.row,readOnly:false) }
        }
    }

    /// Native project controls supply a typed selection. Pin the displayed
    /// result through launch and reuse the standard approval and pickup path.
    private func performProjectAction(_ id: String, row: ComponentJSON, from previous: ComponentActionForm) {
        guard !uncertain, !busy, waiting == nil, online, let page, let lease = serviceDraft,
              let action = page.action(id), let selected = ProjectNativeAction.selected(action,row:row,fields:previous.fields),
              ProjectNativeAction.reserved(profile:binding.text("entry"),operation:id) ||
                (binding.text("entry") == "trello" && ["sections","detail"].contains(id)) else { return }
        launch {
            guard lease.current(client,binding:binding,page:page,online:online),
                  client.projectGrant(action,binding:binding,resource:row.text("resource")),
                  previous.actionID == form.actionID, previous.fields == form.fields,
                  previous.submittedRow == form.submittedRow, previous.result == form.result else { return }
            await apply { try await invoke(selected,row:row,readOnly:false) }
        }
    }

    @ViewBuilder private func bloggerPanel(_ page: ComponentPage) -> some View {
        if let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
           let access = BloggerAccess(client,binding:binding,page:page,fields:form.fields) {
            let revision = blogger.revision
            BloggerPanel(access:access,form:form,editor:$blogger,language: page.copy.controlLanguage) { selection in
                guard !busy, work == nil, waiting == nil, !uncertain, lease == serviceDraft,
                      lease.current(client,binding:binding,page:page,online:online),
                      let next = BloggerEditor.Target(selection), access.blogs.contains(next.blog) else { return }
                blogger.invalidate()
                serviceLinks = nil
                BloggerEditor.select(next,form:&form)
            } perform: { name in
                guard !busy, waiting == nil, !uncertain, let action = page.action(name),
                      access.allowed.contains(name), !BloggerAccess.reads.contains(name) else { return }
                launch {
                    guard lease == serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                          access == BloggerAccess(client,binding:binding,page:page,fields:form.fields),
                          revision == blogger.revision, let input = blogger.claim(name,fields:form.fields),
                          let native = ProjectNativeAction.selected(action,row:input,fields:form.fields) else { return }
                    await apply { try await invoke(native,row:input,readOnly:false) }
                }
            }
            .disabled(busy || work != nil || waiting != nil || uncertain)
        }
    }

    private func perform(_ id: String, row: ComponentJSON) {
        guard !isXeroView else { return }
        guard !isHubSpotView else { return }
        guard !uncertain, !busy, waiting == nil, pendingReview == nil, row != .null || completedAppleWrite != id,
              let action = page?.action(id),
              client.cloudflareOperations(binding)?.contains(action.text("operation")) != false,
              client.vercelOperations(binding)?.contains(action.text("operation")) != false,
              (inbox ?? standaloneWriter)?.operations.contains(action.text("operation")) != false else { return }
        guard !isShopView else { return }
        if isBlogger || client.nativeHostOperation(action,page:binding)?["execution"]?["profile"]?.fieldID == "blogger" {
            guard isBlogger, row == .null, BloggerAccess.reads.contains(id), let page, let lease = serviceDraft,
                  lease.current(client,binding:binding,page:page,online:online),
                  BloggerAccess(client,binding:binding,page:page,fields:form.fields)?.allowed.contains(id) == true
            else { message = L10n.text("Permission denied."); return }
            blogger.invalidate()
        }
        if let operation = client.nativeHostOperation(action,page:binding),
           let profile = operation["execution"]?["profile"]?.fieldID,
           ProjectNativeAction.reserved(profile:profile,operation:operation.fieldID) { return }
        if confluenceView || client.nativeHostOperation(action,page:binding)?["execution"]?["profile"]?.fieldID == "confluence" {
            guard confluenceView, row == .null, let page, let lease = serviceDraft,
                  let access = ConfluenceAccess(client,binding:binding,page:page,fields:form.fields),
                  let read = ConfluenceAccess.read(action,fields:form.fields), access.allowed.contains(id)
            else { message = L10n.text("Permission denied."); return }
            if id == "diff", !ConfluenceAccess.numeric(read.input.text("version")) {
                message = L10n.text("Enter an earlier version to compare.",
                    id: "dashboard.earlierVersion", language: page.copy.controlLanguage)
                return
            }
            performConfluence(read,from:form,lease:lease,access:access)
            return
        }
        // Only folder search accepts declarative input. Even a renamed
        // action may not supply a row, document version or Base digest.
        if let profile = client.nativeHostOperation(action,page:binding)?["execution"]?["profile"]?.fieldID,
           LarkNativeAccess.origins[profile] != nil {
            guard let page, id == "search", action.text("operation") == id, row == .null,
                  profile == binding.text("entry"), let lease = serviceDraft,
                  lease.current(client,binding:binding,page:page,online:online),
                  LarkNativeAccess(client,binding:binding,page:page,fields:form.fields)?.allowed.contains(id) == true
            else { message = L10n.text("Permission denied."); return }
        }
        guard ProjectRowSelection.permits(id,binding:binding,form:&form) else { return }
        let fields = form.fields, epoch = client.epoch
        launch {
            guard client.epoch == epoch, fields == form.fields else { return }
            if id != "save" && id != "preview" { nextcloudStage = nil }
            if inbox != nil {
                let route = InboxAttachmentAction(rawValue:id)
                if route != .preview && route != .save { clearReceived() }
                if route == .save { saveReceipt = nil }
            }
            fileReceipt = nil
            cardReceipt = nil
            appleWrite = nil
            await apply { try await invoke(action, row: row, readOnly: false) }
        }
    }

    private func resolve(_ approval: ComponentJSON, allow: Bool, reopening: PageReviewBookmarks.Review? = nil) {
        guard let id = approval["approval"], let key = UUID(uuidString: approval.text("approval")) else { return }
        launch {
            if let reopening {
                guard formReceipt == key, form.actionID != nil, form.submittedFields == form.fields,
                      workspace.pageReviews.claim(reopening, in: workspace, client: client) else { return }
            } else {
                guard workspace.pageReviews.claim(key, source: binding, planner: false, in: workspace, client: client) else { return }
            }
            defer { workspace.pageReviews.clear(key) }
            formReceipt = nil
            var fields: ComponentClient.Payload = ["approval": id, "allow": .bool(allow)]
            fields["reviewDigest"] = approval["reviewDigest"]
            await apply(approval: allow ? id : nil, rejected: !allow) {
                try await client.pageRequest("approve", binding: binding, fields: fields)
            }
        }
    }

    /// Handle both direct and approved responses here, before any result is
    /// exposed to the page. Reads keep the same row and directory handles.
    private func acceptReceived(_ route:InboxAttachmentAction, output:ComponentJSON, epoch:UUID) async throws {
        guard let row = form.submittedRow, let inbox, inbox.operations.contains(route.rawValue),
              let action = page?.action(route.rawValue), route.matches(action),
              let op = client.nativeHostOperation(action,page:binding), route.accepts(op,profile:binding.text("entry")),
              displayData["inbox"]?.items("items").contains(row) == true else { throw ServerError.invalidResponse }
        switch route {
        case .list:
            let listed = try InboxAttachments(output:output,row:row,binding:binding,epoch:epoch)
            if listed.choices.isEmpty { form.result = .object(["items":.array([])]) }
            else { received = listed }
        case .preview, .save:
            guard let received, received.epoch == epoch, received.binding == binding,
                  let selected = received.selected(form.fields,row:row) else { throw ServerError.invalidResponse }
            if route == .preview {
                filePreview = try selected.preview(output,epoch:epoch)
                form.result = .object(["name":.string(selected.name),"size":.number(Double(selected.size)),
                                       "mediaType":.string(output.text("mediaType"))])
            } else {
                saveReceipt = try selected.receipt(output)
                clearReceived()
                await refresh()
            }
        }
    }

    private func apply(approval: ComponentJSON? = nil, rejected: Bool = false, _ operation: () async throws -> ComponentJSON) async {
        applying = true
        defer { applying = false }
        busy = true
        let submitted = form.fields
        let epoch = client.epoch
        let originalTemplates = templateSource
        let cloud = nextcloudStorage
        let documents = client.serviceDocuments(binding)
        message = nil
        do {
            let response = try await operation()
            try Task.checkCancellation()
            busy = false
            if let originalTemplates, originalTemplates != templateSource { return }
            if let cloud {
                guard online, cloud == nextcloudStorage, submitted == form.fields, epoch == client.epoch,
                      let id = form.actionID, cloud.nextcloud?.allowed.contains(id) == true,
                      response["data"]?["preview"] == nil || id == "preview" || id == "previewfile",
                      response["data"]?["file"] == nil || id == "preview" ||
                        (id == "download" && response["data"]?.text("status") == "ok")
                else { clearDriveAccess(); return }
            }
            if let documents {
                guard online, documents == client.serviceDocuments(binding),
                      let id = form.actionID, let action = page?.action(id),
                      documents.allowed.contains(action.text("operation")),
                      response["data"]?["preview"] == nil || client.isDrivePreview(action,page:binding)
                else { clearDriveAccess(); return }
            }
            form.result = nil
            serviceLinks = nil
            let route = inbox == nil ? nil : form.actionID.flatMap(InboxAttachmentAction.init(rawValue:))
            if route != nil {
                guard submitted == form.fields, epoch == client.epoch, client.bindings.contains(binding),
                      workspace.isConnected, workspace.connectionError == nil, !workspace.hasPendingTransition
                else { clearReceived(revoke:true); return }
                if !["waiting","ok","success","empty"].contains(response.text("status")) { clearReceived() }
            }
            if response.text("status") == "denied" {
                if rejected && rejectServiceAction(response) { return }
                if rejected && (review != nil || page?.editor != nil || page.flatMap({ gitPage($0,data:data) }) != nil) {
                    message = L10n.text("Permission denied.")
                    return
                }
                await revoke(denied: true)
                return
            }
            if try process(response) {
                if let route {
                    try await acceptReceived(route,output:response["data"] ?? .null,epoch:epoch)
                    return
                }
                if review != nil {
                    if review?.acknowledge(response["data"]) != true {
                        message = unconfirmedMessage
                    }
                    return
                }
                let action = form.actionID.flatMap { page?.action($0) }
                if let cloud, let action, action.fieldID == "download", let output = response["data"],
                   output.text("status") == "ok" {
                    guard let row = form.submittedRow, submitted == form.submittedFields,
                          cloud.nextcloud?.permits("download",row:row,listing:data["browse"],fields:submitted) == true
                    else { throw ServerError.invalidResponse }
                    let stage = try NextcloudStagedFile(output:output,row:row,storage:cloud,epoch:epoch)
                    nextcloudStage = stage
                    if submitted.text("name").isEmpty { form.fields = submitted.updating("name",.string(stage.name)) }
                    form.result = stage.visible.updating("summary",output["summary"])
                    return
                }
                if let action, client.nativeFileAction(action,page:binding) == "preview" || client.isDrivePreview(action,page:binding) {
                    guard submitted == form.fields, form.submittedFields == submitted, var output = response["data"],
                          workspace.isConnected, workspace.connectionError == nil, !workspace.hasPendingTransition
                    else { throw CancellationError() }
                    do {
                        if cloud != nil {
                            if action.fieldID == "preview" {
                                guard nextcloudStage?.matches(output) == true else { throw ServerError.invalidResponse }
                            } else {
                                guard let row = form.submittedRow, output["size"] == row["size"],
                                      output.text("name").utf8.elementsEqual(row.text("name").utf8)
                                else { throw ServerError.invalidResponse }
                            }
                        }
                        filePreview = try client.consumeFilePreview(&output,action:action,page:binding,submittedEpoch:epoch)
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        if cloud != nil { nextcloudStage = nil }
                        message = L10n.text("File preview unavailable. Reload and try again.")
                        return
                    }
                    if cloud != nil, let preview = filePreview {
                        form.result = (nextcloudStage?.visible ?? .object([:]))
                            .updating("name",.string(preview.name)).updating("size",.number(Double(preview.size)))
                    } else if documents == nil, output != .null { form.result = output }
                    return
                }
                // A late bitmap whose triggering action disappeared must not
                // fall through to the editor, clipboard or generic result.
                if response["data"]?["preview"]?["type"] == .string("bitmap") {
                    throw ServerError.invalidResponse
                }
                if var output = response["data"], output["contentPreview"] != nil {
                    guard submitted == form.fields, epoch == client.epoch,
                          let action, client.nativeContentAction(action,page:binding) else { throw CancellationError() }
                    if isRSS {
                        guard let rss, output.text("source") == rss.reader.source, output.items("items").count == 1,
                              output.items("items").first?["id"] == form.submittedRow?["id"],
                              output.items("items").first?["version"] == form.submittedRow?["version"]
                        else { throw ServerError.invalidResponse }
                    }
                    contentPreview = try ComponentContentPreview(output:&output,epoch:epoch)
                    form.result = output
                    return
                }
                if submitted == form.fields, epoch == client.epoch, client.bindings.contains(binding) {
                    if let originalTemplates, form.actionID == "templates" {
                        let result = response["data"] ?? .null
                        try templateChoice.accept(result, approval: approval, source: originalTemplates, form: form)
                        form.result = result
                        return
                    }
                    if isXeroView {
                        guard let page, let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                              let access = XeroNativeAccess(client,binding:binding,page:page),
                              let id = form.actionID, access.allowed.contains(id),
                              id == "organisations" || access.tenants.contains(submitted.text("resource")),
                              form.submittedFields == submitted else { discardPage(); return }
                        form.result = response["data"]
                        guard XeroNativeResult(form) != nil else { throw ServerError.invalidResponse }
                        if id == "week", let output = form.result, let resource = submitted["resource"] {
                            client.publishReport(view: binding, input: .object(["resource": resource]),
                                                 data: output, until: lease.deadline(in: client))
                        }
                        return
                    }
                    var visible = response["data"]
                    if let action, let output = visible {
                        metPreview = MetPreview.approved(workspace: workspace, client: client, binding: binding,
                                                         action: action, result: output, approval: approval)
                        serviceLinks = ComponentServiceLinks(workspace: workspace, client: client, binding: binding,
                                                             action: action, result: output, approval: approval)
                        if let op = client.nativeHostOperation(action, page: binding), ServiceLinks.privateOutput(op) {
                            visible = ComponentServiceLinks.pageOutput(output)
                        }
                    }
                    if let editor = page?.editor, let action {
                        guard form.submittedFields == submitted, let output = visible else { return }
                        form.fields = try editor.applying(action.fieldID,output:output,to:submitted,data:actionData)
                    }
                    if let page, let action, let output = visible, let git = gitPage(page,data:data) {
                        form.fields = git.clearSelections(after:action,output:output,page:page,fields:form.fields)
                    }
                    if isBlogger {
                        guard let page, let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                              let access = BloggerAccess(client,binding:binding,page:page,fields:form.fields),
                              let name = form.actionID, access.allowed.contains(name) else { discardPage(); return }
                        switch blogger.receive(visible ?? .null,form:&form,approved:approval != nil) {
                        case .ready: break
                        case .readOnly:
                            message = L10n.text("Preview expired or post is read only. Compare again or check Blogger.",
                                id: "dashboard.bloggerExpired", language: page.copy.controlLanguage)
                        case .unknown:
                            uncertain = BloggerAccess.writes.contains(name)
                            message = uncertain ? unconfirmedMessage : L10n.text("Operation unavailable.")
                        }
                        return
                    }
                    if isHubSpotView {
                        form.result = visible
                        guard let page, hubSpotReceipt(page) != nil else {
                            serviceLinks = nil
                            form.clearSubmission()
                            if draftExpired { discardPage() }
                            else {
                                message = L10n.text("Result expired or could not be verified. Run a new query.",
                                    id: "dashboard.hubspotExpired", language: self.page?.copy.controlLanguage ?? DesktopLocalization.shared.language)
                            }
                            return
                        }
                        return
                    }
                    ProjectRowSelection.received(&form,binding:binding)
                    form.result = visible
                    if confluenceView {
                        guard let page, let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                              let access = ConfluenceAccess(client,binding:binding,page:page,fields:form.fields),
                              let response = ConfluenceSelection(form), access.allowed.contains(response.operation)
                        else { discardPage(); return }
                        if response.verified {
                            confluenceBook.markSaved(response)
                        } else if ConfluenceAccess.writes.contains(response.operation) {
                            form.clearSubmission()
                            message = unconfirmedMessage
                            uncertain = true
                        }
                        return
                    }
                    // Local, paired and approved reads all arrive here. A
                    // receipt cannot revive a selection from an older grant.
                    if isStripeView {
                        guard let page, let access = stripeAccess(page),
                              let read = StripeNativeResult(form,account:access.account),
                              access.allowed.contains(read.operation) else { discardPage(); return }
                        if read.operation == "overdue", let lease = serviceDraft {
                            // This view has one form for several independent actions.
                            let fields = (read.fields.objectValue ?? [:]).filter { StripeNativeAccess.inputs["overdue"]?[$0.key] != nil }
                            client.publishReport(view: binding, input: .object(fields), data: read.output,
                                                 until: lease.deadline(in: client))
                        }
                        return
                    }
                    if isShopView {
                        guard let page, let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                              let access = ShopNativeAccess(client,binding:binding,page:page),
                              let selection = ShopNativeSelection(form,shop:access.shop),
                              access.allowed.contains(selection.read.name) else { discardPage(); return }
                        if selection.read.name == "low", selection.ready {
                            client.publishReport(view: binding, input: selection.read.input, data: selection.result,
                                                 until: lease.deadline(in: client))
                        }
                        return
                    }
                    if binding.text("entry") == "met", let page, let action,
                       ["departments", "search", "next", "object"].contains(action.fieldID) {
                        metSelection = MetSelection.approved(previous: metSelection, workspace: workspace, client: client,
                            binding: binding, page: page, form: form, approval: approval)
                        if metSelection != nil { return }
                    }
                    if let action, let profile = client.nativeHostOperation(action,page:binding)?["execution"]?["profile"]?.fieldID,
                       LarkNativeAccess.origins[profile] != nil {
                        guard let page, let lease = serviceDraft, lease.current(client,binding:binding,page:page,online:online),
                              let access = LarkNativeAccess(client,binding:binding,page:page,fields:form.fields),
                              access.source == profile, access.allowed.contains(action.fieldID),
                              LarkSelection(form,source:profile) != nil else { discardPage(); return }
                        // Explicit navigation replaces the previous response. A write
                        // leaves only its receipt, never a reusable approval or draft.
                        return
                    }
                    comparisonApproval = form.actionID == "compare" ? approval : nil
                    if ProjectRowSelection.preservesResult(form,binding:binding,client:client,page:page) { return }
                    // A new list request can replace the selected row and its
                    // one-shot button. Keep it after a read, refresh after a write.
                    if binding.text("entry") == "carddav", let page, let action,
                       let operation = client.nativeHostOperation(action, page: binding),
                       let effect = CardDAVPage.received(&form, page: page, operation: operation) {
                        switch effect {
                        case .keepRead:
                            if action.fieldID != "emails" ||
                                cardOffer?.accept(response, approval: approval, workspace: workspace) != true {
                                cardOffer = nil
                            }
                        case .refresh(let receipt):
                            data["search"] = nil
                            offers["search"] = nil
                            await refresh(cardSave: receipt)
                        }
                        return
                    }
                    if metPreview != nil || comparison != nil || serviceLinks?.links.readOnly == true { return }
                    rememberAppleWrite()
                }
                // Loading an editor or staging an attachment changes only its
                // local fields. Do not replace source rows or handles under it.
                if let editor = page?.editor, let action,
                   editor.fill.contains(action.fieldID) || editor.append?.action == action.fieldID { return }
                // A local SMTP stage must retain its exact selected identity.
                // Refreshing identities replaces the opaque credential pin.
                if action?.text("operation") == "draft", form.result?.text("status") == "verified",
                   ComponentMailProfile(rawValue:binding.text("entry"))?.sending == true,
                   client.mailOperation("draft",action:"create",view:binding) != nil { return }
                // The task reference belongs to this row. Listing again issues
                // fresh file handles and would hide the pending import receipt.
                if documents != nil, action?.text("operation") == "upload" { return }
                if let action, client.storageRead(action,page:binding) { return }
                // A detail read cannot change the list. Re-reading it here could
                // collapse the selected row and discard a successful sibling read.
                if let page, action?.fieldID == "inspect", githubPulls(page) != nil { return }
                let execution = action.flatMap { client.nativeDocumentExecution($0,page:binding) }
                // A read/stage never changes the original. A committed write
                // must refresh; its receipt outlives the invalidated row.
                if !PageFileSources.preservesSelection(execution) {
                    if page?.rendersResult == true, execution?.text("capability") == "file", let receipt = form.result,
                       receipt["receipt"] != nil {
                        fileReceipt = receipt
                        form.result = nil
                    }
                    await refresh()
                }
            }
        } catch {
            defer { busy = false }
            clearReceived()
            if cloud != nil { nextcloudStage = nil }
            form.result = nil
            guard !Task.isCancelled else { return }
            if serviceDraft != nil && (rejected || draftExpired) {
                await revoke(denied: rejected)
                return
            }
            if case let ServerError.response(status, _) = error, [401, 403, 404].contains(status) {
                await revoke(denied: status == 403)
                return
            }
            let bloggerWrite = isBlogger && form.actionID.map(BloggerAccess.writes.contains) == true
            if isBlogger { blogger.invalidate(); form.clearSubmission() }
            if isBlogger, case ServerError.response(409,_) = error {
                message = L10n.text("The post changed or the preview expired. Your local text is intact. Compare both versions again.",
                    id: "dashboard.bloggerConflict", language: page?.copy.controlLanguage ?? DesktopLocalization.shared.language)
                return
            }
            if case ServerError.response(409,_) = error {
                if confluenceView {
                    form.clearSubmission()
                    serviceLinks = nil
                    message = L10n.text("The page, permissions or draft changed, or the review expired. Your local writing is still here. Check the original and review again.",
                        id: "dashboard.confluenceConflict", language: page?.copy.controlLanguage ?? DesktopLocalization.shared.language)
                    return
                }
                let conflict = isRSS ? page?.copy.message("ui.status.conflict") : nil
                message = conflict ?? L10n.text("Reload before saving.")
                return
            }
            if let approval {
                client.reviewChanged()
                let status = await client.confirmedStatus(of: approval, for: binding)
                if status == "ok", bloggerWrite {
                    uncertain = true
                    message = unconfirmedMessage
                    return
                }
                if status == "ok", inbox == nil || form.actionID.flatMap(InboxAttachmentAction.init(rawValue:)) == nil {
                    if epoch == client.epoch, client.bindings.contains(binding) { rememberAppleWrite() }
                    if appleWrite == nil { message = L10n.text("Completed") }
                    return
                }
                if status != "failed" && status != "denied" {
                    uncertain = true
                    message = unconfirmedMessage
                    return
                }
            }
            message = operationError(error)
        }
    }

    private var unconfirmedMessage: String {
        if inbox != nil, form.actionID == "attachmentsave" {
            return L10n.text("Stopped. Check the result before retrying.")
        }
        if page?.editor != nil {
            return L10n.text("Delivery is unconfirmed. Reopen this page to check the result before retrying.")
        }
        return L10n.text("Delivery is unconfirmed. Check the destination before retrying.")
    }

    private func process(_ response: ComponentJSON) throws -> Bool {
        if let notice = response.appleGatewayNotice {
            checkTemplateAccess(response)
            uncertain = response.text("status") == "unknown"
            form.result = nil
            message = notice
            return false
        }
        switch response.text("status") {
        case "ok", "success", "empty": return true
        case "waiting" where !response.text("approval").isEmpty && !response.text("summary").isEmpty:
            workspace.pageReviews.hold(response, source: binding, target: binding, planner: false,
                                       in: workspace, client: client)
            formReceipt = UUID(uuidString: response.text("approval"))
            waiting = response
        case "denied": form.result = nil; message = L10n.text("Permission denied.")
        case "unknown": uncertain = true; form.result = nil; message = unconfirmedMessage
        default:
            if let state = ExternalServiceState.notice(response), accountBound || state == .timedOut { throw state }
            throw ServerError.response(status: 400, message: response["message"]?.stringValue ?? L10n.text("Operation unavailable."))
        }
        return false
    }
}

/// Responses are data. Only the declared page can create controls and actions.
private struct ComponentResult: View {
    let output: ComponentJSON

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("Result")).desktopUIFont(.headline)
            if output.flag("partial") { Text(L10n.text("Some results are incomplete.")).foregroundStyle(DesktopWarning()) }
            if let code = output["exitCode"]?.intValue, let text = output["output"]?.stringValue {
                LabeledContent(L10n.text("Exit code"), value: String(code)).foregroundStyle(DesktopSecondary())
                ScrollView([.horizontal,.vertical]) {
                    Text(text).desktopCodeFont().textSelection(.enabled)
                }.frame(maxHeight: 250)
            } else if let items = output["records"]?.arrayValue ?? output["items"]?.arrayValue {
                if output["records"] != nil {
                    if !items.isEmpty { Text(L10n.text("Review \(items.count) records before saving.")) }
                    proposalSummary
                }
                if items.isEmpty, !output.flag("partial"), ["", "ok", "success", "empty"].contains(output.text("status")) {
                    Text(L10n.text("No results")).foregroundStyle(DesktopSecondary())
                }
                ForEach(items.indices.prefix(500), id: \.self) { index in
                    let fields = items[index].objectValue ?? [:]
                    ForEach(fields.keys.sorted().prefix(24), id: \.self) { field in
                        LabeledContent(field, value: fields[field]?.printable ?? "").textSelection(.enabled)
                    }
                    Divider()
                }
                DisclosureGroup(L10n.text("JSON")) { Text(output.prettyJSON).desktopCodeFont().textSelection(.enabled) }
            } else {
                Text(output.printable).textSelection(.enabled).desktopUIFont(.callout)
            }
        }
    }

    @ViewBuilder private var proposalSummary: some View {
        if let duplicates = output["duplicates"]?.intValue, duplicates > 0 {
            LabeledContent(L10n.text("Skipped duplicates"), value: String(duplicates))
        }
        let conflicts = output.strings("conflicts")
        if !conflicts.isEmpty {
            LabeledContent(L10n.text("Conflicting IDs"), value: conflicts.joined(separator: ", "))
                .foregroundStyle(DesktopWarning()).textSelection(.enabled)
        }
    }
}
