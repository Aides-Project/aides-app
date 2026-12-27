import AidesCore
import Foundation

extension ResolvedFileLocation {
    /// Revalidate on the caller's own state snapshot, including inside a
    /// commit or device lease check. Actual provider object/version checks
    /// remain mandatory before every read, transfer or write.
    func check(in state:ServerState, device:UUID) throws {
        try Task.checkCancellation()
        try state.requirePairedDevice(device)
        let reference = location.reference
        guard reference.workspace == state.workspaceID, reference.area == binding.area,
              reference.binding == binding.id, reference.page == page.id, location.status == .available,
              reference.project == nil || state.app.projects.contains(where:{ $0.id == reference.project && $0.areaID == reference.area }),
              state.components.settings[binding.id] == settings, let current = try? state.activeBinding(binding.id),
              current.generation == binding.generation, current.version == binding.version,
              current.component == binding.component, current.area == binding.area, state.componentEpoch(current) == areaEpoch,
              settings["resources"]?.strings.contains(resource) == true, operations[.browse]?.page.id == page.id
        else { throw ComponentAdapterError.denied }
        if let target = location.device { try state.requirePairedDevice(target) }
        if provider == .host, state.devices?.host != location.device { throw ComponentAdapterError.denied }
        let connection = settings["connection"]?.uuid
        if let connection, state.accountState(connection) != .active { throw ComponentAdapterError.denied }
        var grants: [UUID:String] = [:]
        for op in operations.values {
            if grants[op.page.id] == op.grant { continue }
            let active = try state.activeBinding(op.page.id)
            guard try state.pageConnector(active).id == current.id,
                  try state.pageGrant(active,current) == op.grant else { throw ComponentAdapterError.denied }
            grants[op.page.id] = op.grant
        }
        let keys = grants.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { grants[$0] }
        let epoch = provider == .host || provider == .apple ? "" :
            connection.flatMap { state.accounts.links[$0]?.generation.uuidString } ?? ""
        let stamp = try TaskBasis.fingerprint(keys + [provider.rawValue,resource,epoch,reference.project?.uuidString ?? ""])
        guard stamp == reference.revision else { throw ComponentAdapterError.denied }
    }
}
