import AidesCore
import Foundation
import Vapor

extension ServerState {
    /// Called once per frozen Area and installation inside the host's startup
    /// transaction. The caller retires work using the old versions returned here.
    mutating func disablePausedFeatures(in area: UUID, installation key: String) throws -> [UUID:ComponentBinding] {
        var retired = [UUID:ComponentBinding]()
        for binding in bindings ?? [] where binding.area == area && binding.component == key {
            guard (0..<Int.max).contains(binding.version), retired[binding.id] == nil else {
                throw Abort(.conflict, reason: "Cannot retire the previous component binding.")
            }
            retired[binding.id] = binding
        }
        guard let workspaceID else { throw Abort(.conflict) }
        if let installation = UUID(uuidString: key) {
            closeActivationChoices(workspace: workspaceID, installation: installation,
                                   area: area, package: installed?[key], retired: retired)
        }
        for index in (bindings ?? []).indices {
            guard let binding = bindings?[index], binding.area == area, binding.component == key else { continue }
            // Keep the generation for outstanding read-only status checks. A
            // subsequent user edit must pass the new version and rotates it.
            bindings?[index].version += 1
            bindings?[index].enabled = false
            if binding.kind == .connector, var fields = components.settings[binding.id]?.objectValue,
               fields["operations"] != nil {
                fields["operations"] = .array([])
                components.settings[binding.id] = .object(fields)
            }
        }
        components.activationReceipts = components.activationReceipts?.filter {
            $0.value["result"]?["area"]?.uuid != area || $0.value["result"]?["installation"]?.text != key
        }
        return retired
    }

    private mutating func closeActivationChoices(workspace: UUID, installation: UUID, area: UUID,
                                                 package: InstalledComponent?, retired: [UUID:ComponentBinding]) {
        var choices = components.activationChoices ?? []
        var covered = Set<UUID>()
        var entries = [EntryKind:Set<String>]()
        for index in choices.indices {
            let old = choices[index]
            guard old.workspace == workspace, old.installation == installation, old.area == area else { continue }
            let binding = old.binding.flatMap { retired[$0] }
            if let binding, binding.kind == old.kind, binding.entry == old.entry {
                covered.insert(binding.id)
            } else if old.binding == nil {
                entries[old.kind, default: []].insert(old.entry)
            }
            // A disabled grant with a stale generation may have been retired
            // by a package upgrade or revoked by the account owner. Never pin
            // it to the latest generation or replace a refusal with a choice.
            let legacy = !old.enabled && old.disabledGeneration == nil
            let wasRetired = binding?.enabled == false &&
                (old.enabled || (legacy && old.version != package?.manifest.version))
            let closing = binding?.enabled == true && old.enabled
            let pinLegacy = legacy && !old.removed && old.requiresReview != true &&
                old.version == package?.manifest.version
            choices[index] = ActivationChoice(
                workspace: workspace, installation: installation, area: area,
                kind: old.kind, entry: old.entry, binding: old.binding,
                version: old.version, reviewed: old.reviewed, selected: [], enabled: false,
                removed: old.removed, requiresReview: wasRetired ? true : old.requiresReview,
                disabledGeneration: closing || pinLegacy ? binding?.generation : old.disabledGeneration)
        }

        let version = package?.manifest.version ?? ""
        for binding in retired.values {
            entries[binding.kind, default: []].insert(binding.entry)
            guard !covered.contains(binding.id) else { continue }
            // No historical choice proves that a previously disabled binding
            // can be resumed. Its full review must still be required.
            choices.append(ActivationChoice(
                workspace: workspace, installation: installation, area: area,
                kind: binding.kind, entry: binding.entry, binding: binding.id,
                version: version, reviewed: [:], selected: [], enabled: false, removed: false,
                requiresReview: binding.enabled ? nil : true,
                disabledGeneration: binding.enabled ? binding.generation : nil))
        }

        // A missing choice normally lets an explicit repair fill a legacy
        // gap. Close that path too, including entries with no resource yet.
        for (kind, entry) in package?.manifest.entries ?? [] where entries[kind]?.contains(entry.id) != true {
            choices.append(ActivationChoice(
                workspace: workspace, installation: installation, area: area,
                kind: kind, entry: entry.id, binding: nil, version: version,
                reviewed: [:], selected: [], enabled: false, removed: false))
        }
        if !choices.isEmpty { components.activationChoices = choices }
    }
}
