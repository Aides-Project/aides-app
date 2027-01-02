import AidesCore
import SwiftUI

/// The destination is the Area that opened this editor. Neither browsing a
/// second Area nor replacing the parent view supplies a new write target.
struct WidgetGallery: View {
    private struct Target: Equatable {
        let workspace: ObjectIdentifier
        let client: ObjectIdentifier
        let area: UUID
        let name: String
        let session: ChatSession?
        let connection: Int

        @MainActor init(_ workspace: Workspace, _ area: Area, _ client: ComponentClient) {
            self.workspace = ObjectIdentifier(workspace)
            self.client = ObjectIdentifier(client)
            self.area = area.id
            name = area.name
            session = ChatSession(workspace)
            connection = workspace.connectionRevision
        }
    }

    private struct Child: Identifiable {
        enum Page {
            case center, members
            case join(ComponentJSON)
            case configure(ContextInstallation)
            case sources(WidgetGalleryPlacement, [WidgetGalleryPlacement.Choice])
        }
        let id = UUID()
        let page: Page
    }

    private enum Section: Hashable {
        case all, added, component(String)
    }

    private typealias History = ManagementHistory<Section>
    private let workspace: Workspace
    private let area: Area
    private let client: ComponentClient
    @ViewState private var target: Target
    @ViewState private var directory: ComponentJSON?
    @ViewState private var history: History
    @ViewState private var drawer = false
    @ViewState private var focusRequested = false
    @ViewState private var query = ""
    @ViewState private var visibleWidth: CGFloat?
    @ViewState private var child: Child?
    @ViewState private var review: OfficialInstallRequest?
    @ViewState private var reloadAfterChild = false
    @ViewState private var pickedSource: (WidgetGalleryPlacement, WidgetGalleryPlacement.Choice)?
    @ViewState private var notice: String?
    @FocusState private var searching: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @Environment(\.displayScale) private var scale

    init(workspace: Workspace, area: Area, client: ComponentClient, initialInstallationID: String?) {
        self.workspace = workspace
        self.area = area
        self.client = client
        _target = ViewState(initialValue: Target(workspace, area, client))
        _directory = ViewState(initialValue: client.catalog?["workspaceID"])
        _history = ViewState(initialValue: History(entry: initialInstallationID.map(Section.component) ?? .all))
    }

    private var valid: Bool {
        target.session != nil && target == Target(workspace, area, client) &&
        client.area == area.id && client.project == nil &&
        (directory == nil || client.catalog == nil || client.catalog?["workspaceID"] == directory) &&
        workspace.state.areas.contains { $0.id == area.id && $0.name == area.name }
    }

    private var heading: String { L10n.text("Edit widgets") }
    private var all: String { L10n.text("All widgets") }
    private var added: String { L10n.text("Added", id: "areaComponentCard.added") }
    private var targetName: String { SidebarName.area(area, in: workspace.state.areas) }
    private var destination: String {
        if client.widgetLayout.readOnlyReason != nil { return targetName }
        return L10n.text("Add to \(targetName)")
    }

    var body: some View {
        Group {
            if valid {
                shell(WidgetGalleryCatalog(workspace: workspace, area: area, client: client))
                    .componentArtwork(client: client, workspace: workspace)
            } else {
                VStack(spacing: 14) {
                    Text(L10n.text("The workspace or Area changed. Reopen the widget gallery."))
                    Button(L10n.text("Done"), action: done).keyboardShortcut(.cancelAction)
                }.padding()
            }
        }
        .managementSheetSize()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("widget-gallery")
        .managementFocusRestore(coveredBy: child != nil)
        .allowsHitTesting(child == nil)
        .accessibilityHidden(child != nil)
        .modalBackdropDismiss(disabled: child != nil) {
            if drawer { drawer = false } else { done() }
        }
        .sheet(item: $child, onDismiss: returned) { layer in
            subpage(layer)
        }
        .environment(\.insideWidgetGallery, true)
        .environment(\.componentSetupNavigation, nil)
        .onChange(of: valid) {
            if !valid {
                child = nil
                review = nil
                pickedSource = nil
                notice = nil
            }
        }
        .onChange(of: client.catalog?["workspaceID"]) {
            if directory == nil { directory = client.catalog?["workspaceID"] }
        }
        .task {
            if valid && client.catalog == nil && client.message == nil { await client.refresh() }
        }
    }

    private func done() {
        if child == nil { dismiss() }
    }

    private func escape() {
        guard child == nil else { return }
        if !query.isEmpty { query = "" }
        else if searching { searching = false }
        else { done() }
    }

    private func shell(_ catalog: WidgetGalleryCatalog) -> some View {
        let selected = catalog.sidebar.first { .component($0.fieldID) == history.page }
        let showingAdded = history.page == .added
        let sections = Set(catalog.sidebar.map { Section.component($0.fieldID) }).union([.all, .added])
        let available: (Section) -> Bool = sections.contains
        let back = history.target(.back, available: available)
        let forward = history.target(.forward, available: available)
        let rows = showingAdded ? [] : catalog.definitions(installationID: selected?.fieldID, query: query)
        return ManagementShell(drawer: $drawer, onEscape: escape, onFind: { focusRequested = true }) { width in
            sidebar(width: width, items: catalog.sidebar, selection: history.page) { section in
                _ = history.leave(.page(section), available: available)
                drawer = false
            }
        } toolbar: { layout in
            ManagementToolbar(compact: layout.compact, title: showingAdded ? targetName : destination, showSidebar: { drawer = true },
                              done: done,
                              back: { if let back { _ = history.leave(back, available: available) } },
                              forward: { if let forward { _ = history.leave(forward, available: available) } },
                              canBack: back != nil, canForward: forward != nil, identifier: "widget-gallery",
                              contextTitle: showingAdded ? added : selected?.componentName ?? all)
            if !rows.isEmpty {
                Text(L10n.text("Samples"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .padding(.horizontal, layout.inset).padding(.bottom, 8)
            }
            if let message = catalog.problem ?? client.widgetLayout.message ?? notice {
                feedback(message, warning: catalog.problem != nil || client.widgetLayout.message != nil)
                    .padding(.horizontal, layout.inset)
                    .padding(.bottom, 8)
            }
        } content: { layout in
            if showingAdded {
                WidgetGalleryAdded(client: client, query: query, valid: { valid }) {
                    query = ""
                    _ = history.leave(.page(.all), available: available)
                }
            } else if rows.isEmpty {
                empty(catalog)
            } else {
                let width = min(visibleWidth ?? layout.paneWidth, layout.paneWidth)
                let metrics = WidgetGalleryMetrics(width: width, scale: scale, font: typography.uiSize, inset: layout.inset)
                gallery(rows, metrics: metrics, grouped: selected == nil, layout: layout)
                    .id([selected?.fieldID ?? "", query])
            }
        }
        .onChange(of: sections, initial: true) {
            guard client.catalog != nil, catalog.problem == nil, !available(history.page) else { return }
            _ = history.leave(.page(.all), available: available)
        }
    }

    private func sidebar(width: CGFloat, items: [ComponentJSON], selection: Section,
                         open: @escaping (Section) -> Void) -> some View {
        let tight = width < typography.uiSize * 12
        let icon = typography.uiSize + 4
        let sources = AreaCardGridMetrics.sources(for: items)
        return VStack(alignment: .leading, spacing: 0) {
            ManagementSidebarHeader(title: heading, identifier: "widget-gallery", back: done) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                    TextField(L10n.text("Search"), text: $query)
                        .focused($searching)
                        .accessibilityLabel(Text(L10n.text("Search widgets")))
                        .accessibilityIdentifier("widget-gallery-search")
                    DesktopClearSearch(text: $query) { searching = true }
                }
                .desktopUIFont(.sidebar).desktopInput(.search)
                .onSubmit { drawer = false }
                .onChange(of: focusRequested, initial: true) {
                    if focusRequested { searching = true; focusRequested = false }
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        CenterNavigationButton(tight: tight, active: selection == .all) {
                            open(.all)
                        } label: {
                            Image(systemName: "square.grid.2x2")
                                .desktopUIFont(.title3)
                                .frame(width: icon)
                                .foregroundStyle(selection == .all ? palette.link : palette.text.color)
                                .accessibilityHidden(true)
                            navLabel(all, selected: selection == .all)
                        }
                        .id(Section.all)
                        .accessibilityIdentifier("widget-gallery-all")
                        CenterNavigationButton(tight: tight, active: selection == .added) {
                            open(.added)
                        } label: {
                            Image(systemName: "checkmark.circle")
                                .desktopUIFont(.title3)
                                .frame(width: icon)
                                .foregroundStyle(selection == .added ? palette.link : palette.text.color)
                                .accessibilityHidden(true)
                            navLabel(added, selected: selection == .added)
                        }
                        .id(Section.added)
                        .accessibilityIdentifier("widget-gallery-added")
                        if !items.isEmpty { Divider().padding(.vertical, 7) }
                        ForEach(items, id: \.fieldID) { item in
                            let selected = selection == .component(item.fieldID)
                            CenterNavigationButton(tight: tight, active: selected) {
                                open(.component(item.fieldID))
                            } label: {
                                InstalledComponentIcon(item: item, size: icon, kind: "color")
                                VStack(alignment: .leading, spacing: 2) {
                                    navLabel(item.componentName, selected: selected)
                                    if let source = sources[item.fieldID] {
                                        Text(verbatim: source).desktopUIFont(.caption)
                                            .foregroundStyle(DesktopSecondary())
                                    }
                                }
                            }
                            .id(Section.component(item.fieldID))
                            .accessibilityIdentifier("widget-gallery-nav-" + item.fieldID)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: selection, initial: true) { proxy.scrollTo(selection) }
            }
            .padding(.horizontal, width >= 212 ? 14 : 9)
        }
    }

    private func navLabel(_ title: String, selected: Bool) -> some View {
        Text(verbatim: title)
            .desktopUIFont(.sidebar, weight: selected ? .medium : .regular)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gallery(_ rows: [WidgetGalleryDefinition], metrics: WidgetGalleryMetrics,
                         grouped: Bool, layout: ManagementLayout) -> some View {
        let extra = layout.inset - metrics.inset
        return ScrollView(metrics.scrollsHorizontally ? [.horizontal, .vertical] : .vertical) {
            LazyVStack(alignment: .leading, spacing: 24) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, definition in
                    let previous = index == 0 ? nil : rows[index - 1]
                    VStack(alignment: .leading, spacing: 14) {
                        if !grouped || previous?.area.id != definition.area.id {
                            if index != 0 { Divider().overlay(palette.edge.color).padding(.horizontal, extra) }
                            if grouped {
                                Text(verbatim: SidebarName.area(definition.area, in: workspace.state.areas))
                                    .desktopUIFont(.title3, weight: .semibold)
                                    .padding(.horizontal, extra)
                                    .accessibilityAddTraits(.isHeader)
                            }
                        }
                        if grouped && (previous?.area.id != definition.area.id ||
                                       previous?.item.fieldID != definition.item.fieldID) {
                            HStack(spacing: 8) {
                                InstalledComponentIcon(item: definition.item, size: 20, kind: "color")
                                Text(verbatim: definition.item.componentName)
                                    .desktopUIFont(.body, weight: .semibold)
                            }
                            .padding(.horizontal, extra)
                            .accessibilityAddTraits(.isHeader)
                        }
                        Text(verbatim: definition.title)
                            .desktopUIFont(.body, weight: grouped ? .medium : .semibold)
                            .padding(.horizontal, extra)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(metrics.rows(definition.sizes), id: \.self) { sizes in
                            HStack(alignment: .bottom, spacing: metrics.geometry.gap) {
                                ForEach(sizes, id: \.self) { size in
                                    card(definition, size: size, geometry: metrics.geometry)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .scrollTargetLayout()
            .frame(width: metrics.width, alignment: .leading)
            .padding(.horizontal, metrics.inset)
            .padding(.bottom, 28)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onScrollGeometryChange(for: CGFloat.self) { $0.visibleRect.width } action: { _, width in
            if width > 0 { visibleWidth = width }
        }
        .modifier(GalleryScrollAnchor())
        .accessibilityIdentifier("widget-gallery-list")
    }

    private func card(_ definition: WidgetGalleryDefinition, size: WidgetGridSize,
                      geometry: WidgetGridGeometry) -> some View {
        let item = definition.item
        let placement = WidgetGalleryPlacement(workspace: workspace, area: area, client: client,
                                              definition: definition, size: size)
        let choices = placement.choices
        let state = Self.presentation(choices, readOnly: client.widgetLayout.readOnlyReason != nil)
        let sample = WidgetGallerySample(
            generation: item.text("generation"), title: definition.title, size: size,
            component: item["manifest"]?.fieldID ?? "", entry: definition.entryID,
            template: item["widgetTemplates"]?[definition.entryID],
            preferences: client.componentPreferences ?? ComponentCopy.preferred, tables: item.componentCopy.tables)
        return WidgetGalleryCard(sample: sample, geometry: geometry, target: destination,
                                 kind: state.kind, status: state.status,
                                 identifier: "widget-gallery-card-" + definition.id + "-" + size.rawValue) {
            guard valid, child == nil else { return }
            if state.kind == .choose {
                present(.sources(placement, choices))
            } else if let choice = choices.first {
                perform(placement, choice)
            }
        }
    }

    static func presentation(_ choices: [WidgetGalleryPlacement.Choice], readOnly: Bool)
        -> (kind: WidgetGalleryCard.Kind, status: String) {
        if readOnly { return (.preview, L10n.text("Preview only")) }
        guard let first = choices.first else { return (.unavailable, L10n.text("Unavailable")) }
        guard choices.count > 1 else { return (kind(first.action), first.label) }
        let choose = L10n.text("Choose source")
        let added = choices.count { $0.action == .added }
        if added == choices.count { return (.added, first.label) }
        if added > 0 { return (.choose, L10n.text("✓ \(added) added") + "\n" + choose) }
        if choices.contains(where: { $0.action == .pending }) {
            return (.choose, L10n.text("Saving…") + "\n" + choose)
        }
        return (.choose, choose)
    }

    private static func kind(_ action: WidgetGalleryPlacement.Action) -> WidgetGalleryCard.Kind {
        switch action {
        case .add: .add
        case .configure, .join: .configure
        case .added: .added
        case .pending: .pending
        case .unavailable: .unavailable
        }
    }

    @ViewBuilder private func empty(_ catalog: WidgetGalleryCatalog) -> some View {
        ScrollView {
            VStack(spacing: 14) {
                if client.catalog == nil && catalog.problem == nil {
                    ProgressView().controlSize(.small)
                } else if !query.trimmed.isEmpty, catalog.problem == nil || client.widgetLayout.readOnlyReason != nil {
                    Text(L10n.text("No matching widgets."))
                    Button(L10n.text("Clear search", id: "centerBrowse.clearSearch")) { query = "" }
                } else if catalog.problem == nil {
                    if let message = catalog.emptyText {
                        Text(verbatim: message)
                        if catalog.canJoin {
                            Button(L10n.text("Add components")) { present(.members) }
                                .accessibilityIdentifier("widget-gallery-members")
                        } else {
                            Button(L10n.text("Browse Component Center")) { present(.center) }
                                .accessibilityIdentifier("widget-gallery-center")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(24)
        }
    }

    private func feedback(_ message: String, warning: Bool) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: message)
                .desktopUIFont(.callout)
                .foregroundStyle(warning ? palette.warning : palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if warning {
                Button(L10n.text("Reload")) { refresh() }
                    .disabled(client.busy || client.widgetLayout.busy)
            } else {
                Button { notice = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(DesktopIconButtonStyle())
                    .accessibilityLabel(L10n.text("Close"))
            }
        }
    }

    private func perform(_ placement: WidgetGalleryPlacement, _ choice: WidgetGalleryPlacement.Choice) {
        guard valid else { return }
        notice = nil
        let item = placement.definition.item
        switch placement.perform(choice) {
        case .join: present(.join(item))
        case .configure: present(.configure(ContextInstallation(item)))
        case .add: break
        default:
            // AppKit can deliver both clicks before SwiftUI updates the button.
            // Re-resolve this definition on the original session and generation.
            // Leave pending, confirmed and receipt-error feedback to the queue.
            if choice.action == .add,
               let current = placement.choices.first(where: { $0.id == choice.id }),
               current.action == .pending || current.action == .added,
               let card = client.widgetLayout.grid?[choice.id], !card.hidden, card.size == placement.size {
                return
            }
            notice = L10n.text("This widget changed. Check its current status and try again.")
        }
    }

    private func present(_ page: Child.Page) {
        guard valid, child == nil, client.widgetLayout.editable else { return }
        switch page {
        case .center, .configure, .members, .join: reloadAfterChild = true
        case .sources: break
        }
        child = Child(page: page)
    }

    @ViewBuilder private func subpage(_ layer: Child) -> some View {
        switch layer.page {
        case .center:
            WorkspaceComponents(workspace: workspace, review: $review, area: area.id)
        case .members:
            AreaAddSheet(workspace: workspace, area: area, client: client)
        case .join(let item):
            AreaJoinReview(workspace: workspace, area: area, client: client, item: item) {
                guard valid, child?.id == layer.id else { return }
                notice = L10n.text("\(item.componentName) joined \(area.name). Select a sample to place a widget.")
                child = nil
            } close: {
                if child?.id == layer.id { child = nil }
            }
        case .configure(let item):
            ContextSettingsSheet(workspace: workspace, area: area.id, installationID: item.id,
                                 generation: item.generation, initialComponents: true)
        case .sources(let placement, let choices):
            sources(placement, choices, layer: layer.id)
        }
    }

    /// Do not carry a source name, index or permission across a catalog change.
    /// A stale picker can be cancelled, but cannot select a replacement binding.
    private func sources(_ placement: WidgetGalleryPlacement, _ choices: [WidgetGalleryPlacement.Choice],
                         layer: UUID) -> some View {
        let current = valid && placement.choices == choices
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.text("Choose source")).desktopUIFont(.headline)
                Spacer()
                Button(L10n.text("Cancel")) {
                    if child?.id == layer { child = nil }
                }.keyboardShortcut(.cancelAction)
            }
            if current {
                Text(verbatim: [placement.definition.title, WidgetGalleryCard.specification(placement.size),
                                destination].joined(separator: "\n"))
                    .foregroundStyle(DesktopSecondary())
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(choices) { choice in
                            HStack {
                                Text(verbatim: choice.source)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button(choice.label) {
                                    guard valid, child?.id == layer else { return }
                                    pickedSource = (placement, choice)
                                    child = nil
                                }
                                .disabled(!Self.kind(choice.action).interactive)
                                .accessibilityLabel(Text(verbatim: [choice.label, choice.source, placement.definition.title,
                                                                    WidgetGalleryCard.specification(placement.size), destination]
                                    .joined(separator: "\n")))
                                .accessibilityIdentifier("widget-gallery-source-" + choice.id)
                            }
                        }
                    }
                }
            } else {
                Text(L10n.text("Sources changed. Return to the gallery to review them."))
            }
        }
        .padding(20)
        .frame(minWidth: 280, idealWidth: 470, maxWidth: .infinity,
               minHeight: 210, idealHeight: 360, maxHeight: .infinity, alignment: .topLeading)
        .presentationSizing(.fitted)
        .presentationBackground(palette.surface.color)
        .desktopUIFont(.body)
        .buttonStyle(.desktopFlat)
        .privacySensitive()
        .accessibilityIdentifier("widget-gallery-sources")
        .modalBackdropDismiss()
    }

    private func returned() {
        guard child == nil else { return }
        // A source may lead to setup. Wait for AppKit to finish removing
        // its picker before presenting another child of this same gallery.
        if let (placement, choice) = pickedSource {
            pickedSource = nil
            perform(placement, choice)
            return
        }
        guard reloadAfterChild else { return }
        reloadAfterChild = false
        refresh()
    }

    private func refresh() {
        Task {
            guard valid, !client.busy, !client.widgetLayout.busy else { return }
            await client.refresh(force: true)
        }
    }
}

/// Joining a component can insert an entire group ahead of the originating
/// card. Anchor to its stable definition ID, never to an array index. Keep
/// scrolling observations local so they do not rebuild the catalog.
private struct GalleryScrollAnchor: ViewModifier {
    @ViewState private var firstVisible: String?

    func body(content: Content) -> some View {
        content.scrollPosition(id: $firstVisible)
    }
}
