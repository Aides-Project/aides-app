import AidesCore
import SwiftUI

struct ComponentSetupNavigation: Sendable {
    let open: @MainActor @Sendable (UUID, WorkspacePage) -> Void
}

extension EnvironmentValues {
    @Entry var componentSetupNavigation: ComponentSetupNavigation?
    @Entry var componentSetupFooter = false
    @Entry var insideWidgetGallery = false
}

/// Short IDs are shared by forks. Confirm both the installation and its exact
/// package generation on the device that opened this flow, including after a refresh.
struct ComponentSetupTarget: Identifiable, Equatable {
    let id: UUID
    let generation: UUID
    let device: UUID
    let reset: Int
    private let title: Title
    private let alternatives: [Title]
    private let origin: String
    let icon: String
    let official: Bool

    // Keep just the names, not a frozen translation or the whole catalog.
    // The installation and generation above remain the authority for setup.
    private struct Title: Equatable, Sendable {
        let id: String
        let fallback: String
        let tables: [String: ComponentJSON]

        init(_ item: ComponentJSON) {
            id = item.fieldID
            fallback = item["manifest"]?.fieldName ?? item.fieldID
            tables = item.componentCopy.tables.compactMapValues { table -> ComponentJSON? in
                guard let name = table["component.name"] else { return nil }
                return .object(["component.name": name])
            }
        }
        var localized: String { ComponentCopy(tables: tables).message("component.name") ?? fallback }
    }

    var name: String { title.localized }
    var disambiguation: String? {
        let current = name
        let conflicts = alternatives.filter { $0.localized == current }
        guard !conflicts.isEmpty else { return nil }
        let short = String(title.id.prefix(8))
        return conflicts.contains { $0.id.hasPrefix(short) } ? title.id : short
    }

    static var importedPackage: String { ccText("Imported package", "本地导入") }

    var source: String {
        switch origin {
        case "official": L10n.text("Official")
        case "local": Self.importedPackage
        default: L10n.text("Community")
        }
    }

    func subtitle(area: String?) -> String {
        // Only show an identifier for otherwise indistinguishable copies.
        [area ?? source, disambiguation].compactMap { $0 }.joined(separator: "\n")
    }

    init?(_ item: ComponentJSON, device: UUID?, reset: Int, alternatives: [ComponentJSON] = []) {
        guard let device, item.canJoinArea, item["manifest"] != nil,
              let id = UUID(uuidString: item.fieldID),
              let generation = UUID(uuidString: item.text("generation")) else { return nil }
        self.id = id
        self.generation = generation
        self.device = device
        self.reset = reset
        title = Title(item)
        self.alternatives = alternatives.filter { $0.fieldID != item.fieldID && $0.canJoinArea }.map(Title.init)
        origin = item.isOfficial ? "official" : item.text("source") == "local" ? "local" : "community"
        icon = item.componentSymbol
        official = OfficialInstallRequest.installed(item) != nil
    }

    func matches(_ item: ComponentJSON) -> Bool {
        item.canJoinArea && item.fieldID == id.uuidString && item.text("generation") == generation.uuidString
    }

    static func resolve(_ receipt: ComponentJSON, in items: [ComponentJSON], device: UUID?, reset: Int) -> Self? {
        let candidates = items.filter {
            $0["id"] == receipt["installation"] && $0["generation"] == receipt["generation"]
        }
        guard candidates.count == 1, let row = candidates.first else { return nil }
        return Self(row, device: device, reset: reset, alternatives: items)
    }

    @MainActor func valid(in workspace: Workspace) -> Bool {
        workspace.deviceID == device && workspace.workspaceResetRevision == reset &&
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition
    }
}

struct ActivationMembershipKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// The confirmation is still owned by the exact preview in the form. The
/// parent only places its button alongside the sheet's dismissal control.
struct ActivationFooterAction: Equatable, Sendable {
    let area: UUID
    let target: ComponentSetupTarget
    let request: String
    let title: String
    let disabled: Bool
    let perform: @MainActor @Sendable () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.area == rhs.area && lhs.target == rhs.target && lhs.request == rhs.request &&
            lhs.title == rhs.title && lhs.disabled == rhs.disabled
    }

    @MainActor var button: some View {
        Button(title) { perform() }
            .buttonStyle(.desktopFlatProminent)
            .disabled(disabled)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityIdentifier("activation-confirm")
    }
}

struct ActivationFooterKey: PreferenceKey {
    static let defaultValue: ActivationFooterAction? = nil
    static func reduce(value: inout ActivationFooterAction?, nextValue: () -> ActivationFooterAction?) {
        if let next = nextValue() { value = next }
    }
}

struct ComponentSetupFlow: View {
    @Environment(\.desktopPalette) private var palette
    let workspace: Workspace
    @Environment(CenterMedia.self) private var media: CenterMedia?
    let target: ComponentSetupTarget
    let close: () -> Void
    let open: (UUID, WorkspacePage) -> Void
    @ViewState private var areaID: UUID?
    @ViewState private var creating = false
    @ViewState private var joined = false
    @ViewState private var primary: ActivationFooterAction?
    @ViewState private var offered = false
    @ViewState private var dirty = false
    @ViewState private var blocked = false
    @ViewState private var pending: Departure?

    private enum Departure: Equatable {
        case back, close, destination(UUID, WorkspacePage)
    }

    private func leave(_ target: Departure, discard: Bool = false) {
        guard !blocked else { return }
        if dirty && !discard { pending = target; return }
        pending = nil
        switch target {
        case .close: close()
        case .back: areaID = nil
        case .destination(let id, let page):
            if id == area?.id && self.target.valid(in: workspace) { open(id, page) }
        }
    }

    private var area: Area? { workspace.state.areas.first { $0.id == areaID } }

    private var artworkEntry: ComponentJSON? {
        guard target.official, target.valid(in: workspace) else { return nil }
        return media?.entry(forInstallation: target.id.uuidString, generation: target.generation.uuidString)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                if area != nil {
                    Button { leave(.back) } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(DesktopIconButtonStyle())
                        .accessibilityLabel(L10n.text("Choose an Area"))
                        .help(L10n.text("Choose an Area"))
                }
                CenterArt(entry: artworkEntry, kind: "color", size: 24, fallback: target.icon)
                PageHeading(target.name, description: target.subtitle(area: area?.name))
            }.padding(20)
            Divider()
            if let area, target.valid(in: workspace) {
                ComponentSettings(workspace: workspace, areaID: area.id, installationID: target.id.uuidString,
                                  setup: target) { page in
                    guard target.valid(in: workspace), area.id == self.area?.id else { return }
                    leave(.destination(area.id, page))
                }.id(area.id)
                .environment(\.componentSetupFooter, true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L10n.text("Choose an Area")).desktopUIFont(.title3, weight: .semibold)
                        SettingsDetail(L10n.text("Workspace host"), value: workspace.componentHostName)
                            .accessibilityIdentifier("setup-workspace-host")
                        Text(ccText("Choose where to use this component. Review actions and data before enabling it.",
                                    "选择使用此组件的领域，启用前可核对操作和数据。"))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        ForEach(workspace.state.areas.sorted { $0.sortOrder < $1.sortOrder }) { item in
                            Button { areaID = item.id } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: item.icon.displaySymbol)
                                        .foregroundStyle(palette.areaIcon(item.tint).color)
                                        .frame(width: 20)
                                    Text(item.name).multilineTextAlignment(.leading)
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }.padding(.vertical, 8).contentShape(.rect)
                            }
                            .accessibilityIdentifier("setup-area-" + item.id.uuidString)
                        }
                        Button { creating = true } label: {
                            Label(L10n.text("New Area"), systemImage: "plus")
                        }
                        .buttonStyle(.desktopFlat)
                        .accessibilityIdentifier("setup-new-area")
                    }.padding(20)
                }
            }
            Divider()
            SettingsActions(alignment: .trailing) {
                Button(joined ? L10n.text("Done") : L10n.text("Set up later")) { leave(.close) }
                    .disabled(blocked)
                    .keyboardShortcut(.cancelAction)
                if let primary, primary.area == area?.id, primary.target == target, target.valid(in: workspace) {
                    primary.button.disabled(blocked)
                }
            }.padding(16)
        }
        .buttonStyle(.desktopFlat)
        .sheet(isPresented: $creating) {
            NewAreaSheet(workspace: workspace) { id in
                if target.valid(in: workspace) { areaID = id }
            }
        }
        .managementDraftGuard(dirty: $dirty, blocked: $blocked, pending: $pending) { leave($0, discard: true) }
        .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace),
                              disabled: blocked || pending != nil || creating) { leave(.close) }
        .onPreferenceChange(ActivationMembershipKey.self) { joined = $0 }
        .onPreferenceChange(ActivationFooterKey.self) { primary = $0 }
        .onAppear {
            if !offered, workspace.state.areas.count == 1 { areaID = workspace.state.areas.first?.id }
            offered = true
        }
        .onChange(of: target.valid(in: workspace), initial: true) { _, valid in if !valid { close() } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("component-setup")
    }
}

/// Only offer destinations whose binding still belongs to this package and Area.
/// Opening a page never creates a binding, refreshes a grant, or starts a chat run.
struct ComponentNextStep: View {
    let client: ComponentClient
    let target: ComponentSetupTarget
    let open: (WorkspacePage) -> Void
    var ready: [ComponentJSON]? = nil

    var body: some View {
        let active = client.bindings.filter { binding in
            guard binding.text("installation") == target.id.uuidString, binding.flag("enabled"),
                  binding.items("projects").isEmpty, client.accountIssue(for: binding) == nil else { return false }
            guard let ready else { return true }
            return ready.contains { row in
                row["binding"] == binding["id"] && row["version"] == binding["version"] &&
                    row.text("status") == "ready" && row.flag("unchanged")
            }
        }
        let pages = active.filter { $0.text("kind") == "view" && !client.pagePresentation($0).needsReview }
        let widgets = active.filter { $0.text("kind") == "widget" && !client.pagePresentation($0).needsReview }
        if !active.isEmpty, let package = client.installations.first(where: target.matches),
           client.isMember(package), client.canUseComponents(for: package) {
            Section {
                SettingsActions {
                    ForEach(pages, id: \.fieldID) { page in
                        Button(L10n.text("Open \(client.entryTitle(page))")) {
                            guard client.installations.contains(package), client.isMember(package), client.canUseComponents(for: package),
                                  client.pages("view").contains(page) else { return }
                            open(.component(page.fieldID))
                        }.accessibilityIdentifier("activation-open-" + page.fieldID)
                    }
                    if widgets.contains(where: { $0["widgetLayout"]?.flag("hidden") != true }) {
                        Button(L10n.text("Open Dashboard")) {
                            guard client.installations.contains(package), client.isMember(package), client.canUseComponents(for: package),
                                  widgets.contains(where: { client.bindings.contains($0) && $0["widgetLayout"]?.flag("hidden") != true })
                            else { return }
                            open(.dashboard)
                        }
                    }
                    if pages.isEmpty && widgets.isEmpty && active.contains(where: { $0.text("kind") == "skill" }) {
                        Text(L10n.text("Type / in a new chat in this Area to choose a skill."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

/// The gallery can outlive a feature refresh. Pin it to the original installation
/// and Area, never to a short component name or the currently selected sidebar row.
@MainActor
struct ComponentGalleryTarget: Identifiable {
    let session: DashboardGalleryTarget
    let installation: ComponentSetupTarget
    let id: UUID

    static func offersWidgets(_ package: ComponentJSON) -> Bool {
        ComponentSettingsEntry.list(in: package).contains { $0.kind == "widget" }
    }

    init?(client: ComponentClient, installation: ComponentSetupTarget, workspace: UUID?) {
        guard let area = client.area,
              let session = DashboardGalleryTarget(client: client, area: area, workspace: workspace),
              client.revision != nil else { return nil }
        self.session = session
        self.id = session.id
        self.installation = installation
        guard matches(client: client, area: area, workspace: workspace) else { return nil }
    }

    func matches(client: ComponentClient, area: UUID, workspace: UUID?) -> Bool {
        guard session.matches(client: client, area: area, workspace: workspace) else { return false }
        // A transient reload is not a decision to close. The gallery separately
        // gates its writes on the live catalog and the installation generation.
        guard client.revision != nil else { return true }
        guard let item = client.installations.first(where: installation.matches) else { return false }
        return client.isMember(item) && client.canUseComponents(for: item) && Self.offersWidgets(item)
    }
}
