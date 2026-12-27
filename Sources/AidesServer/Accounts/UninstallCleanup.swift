import AidesCore
import Foundation

extension ServerState {
    /// Capture exact credential generations inside the same transaction as
    /// the uninstall. Diffing a later snapshot could include another device's
    /// concurrent disconnect. Never store a secret or initiate OAuth traffic.
    mutating func journalUninstall(_ installation: String, previous: [UUID:CJ]) throws -> UUID? {
        let rows = previous.filter {
            $0.value["installation"]?.text == installation && components.connections[$0.key] == nil
        }
        guard !rows.isEmpty else { return nil }
        let id = UUID()
        let stamp = try TaskBasis.fingerprint(["uninstall",installation,id.uuidString])
        var receipt = RetirementReceipt(id:id,scopeDigest:stamp,revision:contextRevision ?? 0,
                                        removing:true,pending:[],results:[])
        for key in rows.keys.sorted() {
            guard let row = rows[key], row["id"]?.uuid == key,
                  row["workspace"] == nil || row["workspace"]?.uuid == workspaceID else {
                throw ComponentAdapterError.invalid
            }
            let generation = row["generation"]?.uuid ?? row["httpGeneration"]?.uuid
            if generation == nil {
                guard row["generation"] == nil, row["httpGeneration"] == nil,
                      row["method"] == nil, row["owner"] == nil else { throw ComponentAdapterError.invalid }
            }
            receipt.pending.append(.init(generation:generation ?? key,legacy:generation == nil))
            receipt.results.append(.init(connection:key,provider:"notRequested"))
        }
        try saveRetirement(receipt)
        return id
    }
}

extension OperationGateway {
    func applyComponentEdit(_ edit: ComponentEdit, device: UUID,
                            state: inout ServerState) throws -> ([URL], UUID?, Set<UUID>) {
        let previous = state.components.connections
        var revoked = Set<UUID>()
        let files = try apply(edit,device:device,state:&state) { revoked.formUnion($0) }
        guard case .uninstall(let installation, _) = edit.change else { return (files,nil,revoked) }
        return (files,try state.journalUninstall(installation,previous:previous),revoked)
    }
}

extension AidesService {
    /// The grants are already fenced. An interruption here is recoverable by
    /// the startup vault reconciliation or a paired Accounts cleanup request.
    @discardableResult
    func finishUninstallCleanup(_ id: UUID?) async throws -> CJ {
        guard let id else { return .object([:]) }
        let vault = HostAccountVault(host:host)
        return try await store.update { state in
            let receipt = try state.cleanRetirement(id,vault:vault)
            guard receipt.pending.isEmpty else { return receipt.projection }
            state.accountRetirements?[id] = nil
            return .object([:])
        }
    }
}
