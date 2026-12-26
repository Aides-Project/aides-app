import AidesCore
import Foundation

extension ServerState {
    /// Repair may fill gaps in a legacy installation. An entry introduced by
    /// an upgrade is not such a gap, even if it shares another entry's ID.
    /// Remember the distinction per Area, including Areas with no live grants.
    mutating func prepareActivationUpgrade(from old: InstalledComponent, to next: InstalledComponent) throws {
        let key = next.storageKey
        let linked = (bindings ?? []).filter { $0.component == key }
        cancelComponentReviews(Set(linked.map(\.id)))
        guard let workspaceID, let installation = next.installation else { return }
        let history = (components.activationChoices ?? []).filter {
            $0.workspace == workspaceID && $0.installation == installation
        }
        let areas = Set(componentMembership.compactMap { $0.value.contains(key) ? $0.key : nil })
            .union(history.map(\.area))
        guard !areas.isEmpty else { return }

        for (kind, entry) in next.manifest.entries {
            let prior = old.manifest.entries.first { $0.0 == kind && $0.1.id == entry.id }?.1
            let previous = prior.flatMap { old.definitions?[$0.entry] }
            let current = next.definitions?[entry.entry]
            let changed = prior?.entry != entry.entry || prior?.requires != entry.requires ||
                prior?.optionalRequires != entry.optionalRequires || old.hashes[entry.entry] != next.hashes[entry.entry]
            // A paused grant can be inspected in the advanced editor. A
            // matching operation ID alone cannot preselect a new destination,
            // execution program or data scope when it is re-enabled there.
            let before = try ActivationChoice.signatures(previous, package: old)
            let after = try ActivationChoice.signatures(current, package: next)
            guard changed || before != after else { continue }
            let matching = linked.filter { $0.kind == kind && $0.entry == entry.id }
            if kind == .connector {
                for binding in matching {
                    guard var fields = components.settings[binding.id]?.objectValue,
                          let ops = fields["operations"]?.strings else { continue }
                    let allowed = ops.filter { before[$0] != nil && before[$0] == after[$0] }
                    fields["operations"] = .array(allowed.map(CJ.string))
                    components.settings[binding.id] = .object(fields)
                }
            }
            for area in areas where !matching.contains(where: { $0.area == area }) {
                if let prior = history.first(where: { $0.area == area && $0.kind == kind && $0.entry == entry.id }) {
                    // Preserve a deliberate refusal. A pending connector with a
                    // reviewed scope is rechecked per operation in the planner.
                    if prior.removed || !prior.enabled || (kind == .connector && !prior.reviewed.isEmpty) { continue }
                    components.activationChoices?.removeAll {
                        $0.matches(workspaceID, installation, area, kind, entry.id) && $0.binding == nil
                    }
                }
                var choice = ActivationChoice(workspace: workspaceID, installation: installation, area: area,
                                              kind: kind, entry: entry.id, binding: nil, version: old.manifest.version,
                                              reviewed: before, selected: [], enabled: false, removed: false)
                choice.requiresReview = true
                if components.activationChoices == nil { components.activationChoices = [] }
                components.activationChoices?.append(choice)
            }
        }
    }
}
