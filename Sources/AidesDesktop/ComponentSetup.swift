import AidesCore
import SwiftUI

struct ComponentSetupNavigation: Sendable {
    let open: @MainActor @Sendable (UUID, WorkspacePage) -> Void
}

extension EnvironmentValues {
    @Entry var componentSetupNavigation: ComponentSetupNavigation?
}

/// Short IDs are shared by forks. Confirm both the installation and its exact
/// package generation on the device that opened this flow, including after a refresh.
struct ComponentSetupTarget: Identifiable, Equatable {
    let id: UUID
    let generation: UUID
    let device: UUID
    let reset: Int
    let name: String
    let source: String
    let icon: String
    let official: Bool

    init?(_ item: ComponentJSON, device: UUID?, reset: Int) {
        guard let device, item.canJoinArea, let manifest = item["manifest"],
              let id = UUID(uuidString: item.fieldID),
              let generation = UUID(uuidString: item.text("generation")) else { return nil }
        self.id = id
        self.generation = generation
        self.device = device
        self.reset = reset
        name = item.componentCopy.message("component.name") ?? manifest.fieldName
        source = item.sourceLabel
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
        return Self(row, device: device, reset: reset)
    }

    @MainActor func valid(in workspace: Workspace) -> Bool {
        workspace.deviceID == device && workspace.workspaceResetRevision == reset &&
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition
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

    private var area: Area? { workspace.state.areas.first { $0.id == areaID } }

    private var artworkEntry: ComponentJSON? {
        guard target.official, target.valid(in: workspace) else { return nil }
        return media?.entry(forInstallation: target.id.uuidString, generation: target.generation.uuidString)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                if area != nil {
                    Button { areaID = nil } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(DesktopIconButtonStyle())
                        .accessibilityLabel(L10n.text("Choose an Area"))
                        .help(L10n.text("Choose an Area"))
                }
                CenterArt(entry: artworkEntry, kind: "color", size: 24, fallback: target.icon)
                PageHeading(target.name, description: [area?.name, target.source].compactMap { $0 }.joined(separator: " · "))
            }.padding(20)
            Divider()
            if let area, target.valid(in: workspace) {
                ComponentSettings(workspace: workspace, areaID: area.id, installationID: target.id.uuidString,
                                  setup: target) { page in
                    guard target.valid(in: workspace), area.id == self.area?.id else { return }
                    open(area.id, page)
                }.id(area.id)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L10n.text("Choose an Area")).desktopUIFont(.title3, weight: .semibold)
                        Text(L10n.text("Choose an Area, then add the component or edit its permissions."))
                            .desktopUIFont(.callout).foregroundStyle(.secondary)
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
            HStack {
                Spacer()
                Button(area == nil ? L10n.text("Set up later") : L10n.text("Done"), action: close)
                    .keyboardShortcut(.cancelAction)
            }.padding(16)
        }
        .buttonStyle(.desktopFlat)
        .sheet(isPresented: $creating) {
            NewAreaSheet(workspace: workspace) { id in
                if target.valid(in: workspace) { areaID = id }
            }
        }
        .onChange(of: target.valid(in: workspace), initial: true) { _, valid in if !valid { close() } }
        .accessibilityIdentifier("component-setup")
    }
}

/// Only offer destinations whose binding still belongs to this package and Area.
/// Opening a page never creates a binding, refreshes a grant, or starts a chat run.
struct ComponentNextStep: View {
    let client: ComponentClient
    let target: ComponentSetupTarget
    let open: (WorkspacePage) -> Void

    var body: some View {
        let active = client.bindings.filter {
            $0.text("installation") == target.id.uuidString && $0.flag("enabled") && $0.items("projects").isEmpty
        }
        let pages = active.filter { $0.text("kind") == "view" && !client.pagePresentation($0).needsReview }
        let widgets = active.contains { $0.text("kind") == "widget" && !client.pagePresentation($0).needsReview }
        if !active.isEmpty {
            Section {
                SettingsActions {
                    ForEach(pages, id: \.fieldID) { page in
                        Button(L10n.text("Open \(client.entryTitle(page))")) { open(.component(page.fieldID)) }
                    }
                    if widgets { Button(L10n.text("Open Dashboard")) { open(.dashboard) } }
                    if pages.isEmpty && !widgets {
                        if active.contains(where: { $0.text("kind") == "skill" }) {
                            Text(L10n.text("Type / in a new chat in this Area to choose a skill."))
                        }
                        if active.contains(where: { $0.text("kind") == "connector" }) {
                            Button(L10n.text("Open Activity")) { open(.activity) }
                        }
                    }
                }
            }
        }
    }
}
