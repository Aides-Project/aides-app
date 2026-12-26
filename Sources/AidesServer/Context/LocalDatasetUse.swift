import AidesCore
import Foundation

/// Host-side restrictions for private workspace records. A package ID can
/// narrow access, never establish provenance or confer a permission. Once
/// classified, the dataset remains restricted across removal and transfer.
enum LocalDatasetUse {
    static func sensitive(_ package: InstalledComponent) -> Bool {
        ["nutrition", "travel", "bookmarks", "books"].contains(package.manifest.id)
    }

    static func sensitive(_ set: ComponentDataset, in state: ServerState) -> Bool {
        if set.privateLocal == true || set.favoriteBinding != nil { return true }
        guard set.definition != ComponentDataset.documents else { return false }
        return [set.source, set.manager].contains { id in
            guard let id, let package = state.installed?[id.uuidString] else { return false }
            return sensitive(package)
        }
    }

    /// Treat the whole connector as one source. A second script or operation
    /// on this binding must not relay values via HTTP, CLI or host inference.
    static func applies(_ binding: ComponentBinding, in state: ServerState) -> Bool {
        if let package = state.installed?[binding.component], sensitive(package),
           package.definition(binding)?["datasets"]?.list.isEmpty == false { return true }
        return ServerState.datasetIDs(state.components.settings[binding.id]).contains { id in
            guard let set = state.components.datasets[id] else { return false }
            // The owning connector is mixed. Its remote operations retain
            // their service policy and its bookmarks have a separate policy.
            if set.favoriteBinding == binding.id, let package = state.installed?[binding.component],
               KnowledgeFavorites.detail(binding.entry, package: package) != nil { return false }
            return sensitive(set, in: state)
        }
    }

    private static func read(_ op: CJ) -> Bool {
        guard op["connection"] == nil, op["effects"]?.strings == ["read"],
              let execution = op["execution"], execution["proposes"] == nil else { return false }
        return execution["adapter"] == .string("storage") &&
            ["list", "get", "summary"].contains(execution["action"]?.text ?? "")
    }

    /// The local model may receive a bounded read, never a proposed write
    /// or a file. Script dependencies do not become standalone Agent tools.
    static func uses(_ op: CJ, in definition: CJ) -> Set<DataPurpose> {
        guard op["connection"] == nil, let execution = op["execution"] else { return [] }
        let model = OperationEligibility.permits(op, "agent")
        if read(op) { return model ? [.display, .localModel] : [.display] }
        switch execution["adapter"]?.text {
        case "storage":
            guard ["commit", "delete"].contains(execution["action"]?.text ?? ""),
                  Set(op["effects"]?.strings ?? []).isSubset(of: ["create", "update", "delete"]),
                  OperationEligibility.permits(op, "view") else { return [] }
            // User-authored records are written only under the existing
            // manage grant and exact native write approval. No derived storage.
            return [.display]
        case "files":
            guard execution["action"] == .string("read"), op["effects"]?.strings == ["read"],
                  OperationEligibility.permits(op, "script") else { return [] }
            return [.display]
        case "javascript":
            guard op["effects"]?.strings == ["read"], execution["proposes"] == nil else { return [] }
            let reads = execution["reads"]?.strings ?? []
            var local = model && !reads.isEmpty
            for name in reads {
                guard let child = definition["operations"]?.list.first(where: { $0["id"] == .string(name) }),
                      OperationEligibility.permits(child, "script") else { return [] }
                if read(child) { continue }
                guard child["execution"]?["adapter"] == .string("files"),
                      child["effects"]?.strings == ["read"], child["connection"] == nil else { return [] }
                local = false
            }
            return local ? [.display, .localModel] : [.display]
        default: return []
        }
    }

    static func grant(_ op: CJ, binding: ComponentBinding, state: ServerState) throws -> DataPurposeGrant {
        let denied = ComponentAdapterError.denied
        guard let workspace = state.workspaceID, binding.kind == .connector,
              let package = state.installed?[binding.component], package.storageKey == binding.component,
              let generation = package.generation, let definition = package.definition(binding),
              definition["operations"]?.list.contains(op) == true,
              let name = op["id"]?.stringValue, let execution = op["execution"],
              let settings = state.components.settings[binding.id], settings["connection"] == nil,
              let enabled = settings["operations"]?.strings, enabled.contains(name),
              state.connectionEnabled(for: binding.id) else { throw denied }
        let pin = try TaskBasis.fingerprint(binding)
        guard try TaskBasis.fingerprint(state.activeBinding(binding.id)) == pin else { throw denied }
        var ceiling = uses(op, in: definition)
        guard !ceiling.isEmpty else { throw denied }
        let ids = ServerState.datasetIDs(settings)
        var sources = ["private-local-v1", workspace.uuidString, generation.uuidString, package.digest ?? "",
                       pin, try state.agentGrant(binding, settings), try TaskBasis.fingerprint(op)]
        // Pin every input, including script-only slots. An approved write
        // verifies its expected revision atomically in ComponentDataset.perform.
        let writing = ["commit", "delete"].contains(execution["action"]?.text ?? "")
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let set = state.components.datasets[id], set.area == binding.area,
                  set.copiesVerified != false else { throw denied }
            sources += [id.uuidString, set.manager?.uuidString ?? "", try TaskBasis.fingerprint(set.definition)]
            if !writing { sources.append(String(set.revision)) }
            if set.manager?.uuidString != binding.component { ceiling.remove(.localModel) }
        }
        if !sensitive(package) || ids.isEmpty { ceiling.remove(.localModel) }
        if execution["adapter"] == .string("storage") {
            _ = try state.grantedDataset(binding, execution: execution)
        }
        for name in execution["reads"]?.strings ?? [] {
            guard enabled.contains(name),
                  let child = definition["operations"]?.list.first(where: { $0["id"] == .string(name) }),
                  let access = child["execution"] else { throw denied }
            if access["adapter"] == .string("storage") {
                _ = try state.grantedDataset(binding, execution: access)
            }
        }
        let consent = try DataPurposeConsent(settings)
        let expires = settings["expires"]?.intValue.map { Date(timeIntervalSince1970: Double($0)) }
        return DataPurposeGrant(source: try TaskBasis.fingerprint(sources),
            expiresAt: min(.now.addingTimeInterval(900), expires ?? .distantFuture),
            platform: ceiling, user: consent.user, resource: consent.ceiling(for: []),
            selection: ceiling, sensitivity: [.display, .localModel])
    }
}
