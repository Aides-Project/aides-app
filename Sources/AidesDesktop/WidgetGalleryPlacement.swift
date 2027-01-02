import AidesCore
import Foundation

/// The originating Area identifies a *definition* only. Resolve every grant,
/// source label and grid position in the client of the destination Dashboard.
@MainActor
struct WidgetGalleryPlacement {
    let workspace: Workspace
    let area: Area
    let client: ComponentClient
    let definition: WidgetGalleryDefinition
    let size: WidgetGridSize

    enum Action: Equatable { case add, join, configure, pending, added, unavailable }

    struct Choice: Identifiable, Equatable {
        let id: String
        let source: String
        let label: String
        let action: Action
        // A selector can outlive a refresh, a change in the set of eligible
        // sources, or the widget size the user was looking at.
        fileprivate let definitionID: String
        fileprivate let size: WidgetGridSize
        fileprivate let epoch: UUID
        fileprivate let connection: Int
        fileprivate let version: Int?
    }

    var choices: [Choice] {
        guard definition.sizes.contains(size),
              let item = definition.current(workspace: workspace, area: area, client: client),
              client.canUseComponents(for: item), client.widgetLayout.editable,
              let rows = client.catalog?["bindings"]?.arrayValue else { return [] }
        guard client.isMember(item) else {
            guard AreaComponentActivation.canAdd(client: client, item: item) else { return [] }
            return [choice(.join, L10n.text("Add \(item.componentName) to \(area.name)"))]
        }

        let bindings = client.bindings.filter {
            $0["installation"] == item["id"] && $0.text("entry") == definition.entryID &&
            $0.text("kind") == "widget" && $0["projects"]?.arrayValue?.isEmpty == true
        }.sorted { $0.fieldID < $1.fieldID }
        guard !bindings.isEmpty else {
            return [choice(.configure, L10n.text("Set up to add"))]
        }
        let ids = Set(bindings.map(\.fieldID))
        guard ids.count == bindings.count,
              ids.allSatisfy({ UUID(uuidString: $0)?.uuidString == $0 }),
              rows.count(where: { ids.contains($0.fieldID) }) == bindings.count else { return [] }

        let states = bindings.map { status($0, item: item) }
        let sources = zip(bindings, states).map { binding, state in
            bindings.count > 1 ? sourceLabel(binding, action: state.0) : ""
        }
        let counts = Dictionary(grouping: sources, by: { $0 }).mapValues(\.count)
        return bindings.indices.map { index in
            let binding = bindings[index]
            let name = sources[index]
            var source = name
            if counts[name, default: 0] > 1 {
                let prefix = String(binding.fieldID.prefix(8))
                let unique = ids.contains { $0 != binding.fieldID && $0.hasPrefix(prefix) } ? binding.fieldID : prefix
                source += " (\(unique))"
            }
            let (action, label) = states[index]
            return choice(action, label, binding: binding, source: source)
        }
    }

    /// Join and configure only open the existing review flow. Even a verified
    /// join does not imply consent to place a newly created or restored grant.
    /// For grid edits the queue owns deduplication, receipt and readback.
    func perform(_ choice: Choice) -> Action {
        guard choices.contains(choice) else { return .unavailable }
        switch choice.action {
        case .add: return client.widgetLayout.place(choice.id, size: size) ? .add : .unavailable
        case .join, .configure: return choice.action
        case .pending, .added, .unavailable: return .unavailable
        }
    }

    /// The size identifies a layout slot, never a new grant. Resolve the
    /// connection, source and version against the original binding.
    private func instanceID(_ binding: ComponentJSON) -> String {
        WidgetGridItem.instanceID(bindingID: binding.fieldID, size: size)
    }

    private func choice(_ action: Action, _ label: String, binding: ComponentJSON? = nil, source: String = "") -> Choice {
        Choice(id: binding.map(instanceID) ?? definition.id, source: source, label: label, action: action,
               definitionID: definition.id, size: size, epoch: client.epoch,
               connection: workspace.connectionRevision, version: binding?["version"]?.intValue)
    }

    private func status(_ binding: ComponentJSON, item: ComponentJSON) -> (Action, String) {
        let layout = client.widgetLayout
        let id = instanceID(binding)
        if layout.pending.contains(id) { return (.pending, L10n.text("Saving…")) }
        if binding["configuredEnabled"] == .bool(false) {
            return (.configure, L10n.text("Enable to add"))
        }
        guard binding.flag("enabled"), !expired(binding), !layout.isPlaceholder(id),
              client.accountIssue(for: binding) == nil, !DashboardWidgetAccess.needsRepair(binding, in: client) else {
            return (.configure, L10n.text("Check setup"))
        }
        if let sourceID = binding["connector"]?.stringValue {
            let candidates = client.bindings.filter { $0.fieldID == sourceID }
            guard candidates.count == 1, let connector = candidates.first,
                  connector["configuredEnabled"] != .bool(false), !expired(connector) else {
                return (.configure, L10n.text("Check connection"))
            }
        }
        guard layout.matches(binding, installation: item) else {
            return (.unavailable, L10n.text("Reload widgets"))
        }
        // The host only stores sizes that have already existed. A missing
        // slot is placeable only after verifying its original binding.
        if let card = layout.grid?[id], !card.hidden {
            return (.added, L10n.text("Added", id: "areaComponentCard.added"))
        }
        guard layout.canEdit else { return (.unavailable, L10n.text("Please wait")) }
        return (.add, L10n.text("Add"))
    }

    private func expired(_ row: ComponentJSON) -> Bool {
        guard let expires = row["expires"]?.intValue else { return false }
        return Double(expires) <= Date.now.timeIntervalSince1970
    }

    /// Labels are for a target-side source picker only, never sample content.
    /// A replaced connector's account must not be shown for an old widget.
    private func sourceLabel(_ binding: ComponentJSON, action: Action) -> String {
        let alias = client.widgetLayout.name(instanceID(binding))
        let name = alias.isEmpty ? client.entryTitle(binding) : alias
        let title = name.trimmed.isEmpty ? definition.entryID : name
        guard action == .add || action == .added else { return title }
        let presentation = client.pagePresentation(binding)
        guard !presentation.needsReview, !presentation.sourceSummary.isEmpty else { return title }
        return title + "\n" + presentation.sourceSummary
    }
}
