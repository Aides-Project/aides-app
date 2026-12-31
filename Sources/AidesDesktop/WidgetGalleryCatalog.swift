import AidesCore
import Foundation

/// An editor can outlive its original host or Area. Keep only the identity of
/// the session that supplied the definitions, never a client in a preview.
private struct GalleryScope: Equatable {
    let workspace: ObjectIdentifier
    let host: UUID
    let session: ChatSession
    let connection: Int
    let client: ObjectIdentifier
    let target: UUID
    let epoch: UUID

    @MainActor init?(workspace: Workspace, area: Area, client: ComponentClient) {
        guard let session = ChatSession(workspace), client.area == area.id, client.project == nil,
              let host = UUID(uuidString: client.catalog?.text("workspaceID") ?? ""),
              workspace.currentWorkspaceID.map({ $0 == host }) ?? true,
              workspace.state.areas.contains(where: { $0.id == area.id && $0.name == area.name })
        else { return nil }
        self.workspace = ObjectIdentifier(workspace)
        self.host = host
        self.session = session
        self.connection = workspace.connectionRevision
        self.client = ObjectIdentifier(client)
        self.target = area.id
        self.epoch = client.epoch
    }
}

struct WidgetGalleryDefinition: Identifiable {
    let area: Area
    let item: ComponentJSON
    let entryID: String
    let title: String
    let sizes = WidgetGridSize.allCases
    fileprivate let scope: GalleryScope

    var id: String {
        [area.id.uuidString, item.fieldID, item.text("generation"),
         item["manifest"]?.text("version") ?? "", entryID].joined(separator: ":")
    }

    /// Resolve again on click, including a click in a nested source picker.
    /// Only the definition crosses Areas. Placement resolves the target's own
    /// membership, grants and eligible instances separately.
    @MainActor func current(workspace: Workspace, area target: Area, client: ComponentClient) -> ComponentJSON? {
        guard GalleryScope(workspace: workspace, area: target, client: client) == scope,
              client.supportsMembership, client.message == nil,
              workspace.state.areas.contains(where: { $0.id == area.id && $0.name == area.name }),
              let row = CenterAreaStatus.current(item, in: client), row.canJoinArea, !row.flag("upgradeClient"),
              AreaComponentActivation.validMembers(row), row.strings("memberAreas").contains(area.id.uuidString),
              row["manifest"]?["widgets"] == item["manifest"]?["widgets"],
              row["widgetTemplates"]?[entryID] == item["widgetTemplates"]?[entryID]
        else { return nil }
        return row
    }
}

/// One rendering snapshot. Installation metadata is already scoped by the
/// current host. Intersect membership with the visible Areas on this client;
/// never query other Areas or derive availability from bindings or datasets.
@MainActor
struct WidgetGalleryCatalog {
    private(set) var sidebar = [ComponentJSON]()
    private(set) var problem: String?
    private(set) var emptyText: String?
    private(set) var canJoin = false
    private var entries = [WidgetGalleryDefinition]()

    init(workspace: Workspace, area: Area, client: ComponentClient) {
        if let message = client.message {
            problem = message
            return
        }
        guard ChatSession(workspace) != nil else {
            problem = L10n.text("Reconnect in Settings → Server to manage components.")
            return
        }
        guard client.catalog != nil else { return } // Initial load or revalidation.
        let areas = workspace.state.areas
        guard let scope = GalleryScope(workspace: workspace, area: area, client: client),
              Set(areas.map(\.id)).count == areas.count else {
            problem = L10n.text("Reload before saving.")
            return
        }
        guard client.membershipProjectionComplete else {
            problem = ComponentClient.hostUpdateHint
            return
        }

        var groups = [String: [WidgetGalleryDefinition]]()
        var candidates = [ComponentJSON]()
        var incomplete = false
        var unavailable = false
        let visible = Dictionary(uniqueKeysWithValues: areas.map { ($0.id.uuidString, $0) })
        let installed = client.installations
        // Resolve the language fallback chain once per installation, not per
        // comparison. Preserve the manifest's ordering inside each component.
        let packages = installed.map { (name: $0.componentName, item: $0) }.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.item.fieldID < rhs.item.fieldID : order == .orderedAscending
        }
        for (_, item) in packages {
            guard item.canJoinArea, !item.flag("upgradeClient") else {
                unavailable = true
                continue
            }
            guard let manifest = item["manifest"], manifest.objectValue != nil,
                  manifest["widgets"] == nil || manifest["widgets"]?.arrayValue != nil else {
                incomplete = true
                continue
            }
            let widgets = ComponentSettingsEntry.list(in: item).filter { $0.kind == "widget" }
            guard !widgets.isEmpty else { continue }
            let keys = widgets.map(\.definition.fieldID)
            guard UUID(uuidString: item.fieldID)?.uuidString == item.fieldID,
                  UUID(uuidString: item.text("generation")) != nil,
                  !manifest.fieldID.isEmpty, !manifest.text("version").isEmpty,
                  keys.allSatisfy({ !$0.isEmpty }), Set(keys).count == keys.count else {
                incomplete = true
                continue
            }
            if client.isMember(item) {
                sidebar.append(item)
            } else {
                candidates.append(item)
            }
            let sources = item.strings("memberAreas").compactMap { visible[$0] }
            guard !sources.isEmpty else { continue }
            for widget in widgets {
                let key = widget.definition.fieldID
                // Reuse the client language and legacy title resolution without
                // supplying a binding, nickname, source or user configuration.
                let title = client.entryTitle(.object([
                    "installation": .string(item.fieldID), "kind": .string("widget"), "entry": .string(key)
                ]))
                for source in sources {
                    groups[source.id.uuidString, default: []].append(WidgetGalleryDefinition(
                        area: source, item: item, entryID: key, title: title, scope: scope))
                }
            }
        }
        entries = groups[area.id.uuidString] ?? []
        for source in Area.ordered(areas) where source.id != area.id {
            entries.append(contentsOf: groups[source.id.uuidString] ?? [])
        }
        // Keep the verified definitions searchable on read-only hosts. Do not
        // send users through an activation flow that cannot place a widget.
        if let reason = client.widgetLayout.readOnlyReason {
            problem = reason.message
            return
        }
        if incomplete {
            problem = L10n.text("Some widget definitions could not be verified. Reload the gallery.")
        }
        guard entries.isEmpty, problem == nil else { return }
        canJoin = candidates.contains { AreaComponentActivation.canAdd(client: client, item: $0) }
        if installed.isEmpty {
            emptyText = L10n.text("No components are installed in this workspace.")
        } else if canJoin && client.members.isEmpty {
            emptyText = L10n.text("Add a component with widgets to this Area.")
        } else if canJoin {
            emptyText = L10n.text("None of the components in this Area include widgets.")
        } else if !candidates.isEmpty {
            problem = ComponentClient.hostUpdateHint
        } else if unavailable {
            emptyText = L10n.text("No widgets are available. Check installed components in Component Center.")
        } else {
            emptyText = L10n.text("Installed components do not include widgets.")
        }
    }

    func definitions(installationID: String?, query: String) -> [WidgetGalleryDefinition] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            if let installationID, entry.area.id != entry.scope.target || entry.item.fieldID != installationID {
                return false
            }
            guard !search.isEmpty else { return true }
            return entry.title.localizedStandardContains(search) ||
                entry.item.componentName.localizedStandardContains(search) ||
                entry.area.name.localizedStandardContains(search) ||
                entry.entryID.localizedStandardContains(search) ||
                entry.item["manifest"]?.fieldName.localizedStandardContains(search) == true
        }
    }
}
