import AidesCore
import Foundation

extension ServerState {
    /// Commit the exact residue with the local revocation. A failed unlink
    /// or a crash before cleanup is recoverable through the Accounts API.
    mutating func journalRevokedDrive(_ account: HostAccount) throws -> UUID? {
        // Gmail shares the Google grant cleanup protocol with Drive.
        guard AccountRecovery.googleProfiles.contains(account.declaration) else { return nil }
        guard account.workspace == workspaceID, components.connections[account.id] == nil,
              accounts.links[account.id]?.recovery?["row"]?["generation"] == .id(account.generation)
        else { throw ComponentAdapterError.conflict }
        let id = UUID()
        let stamp = try TaskBasis.fingerprint(["revoked",account.id.uuidString,id.uuidString])
        try saveRetirement(RetirementReceipt(id:id,scopeDigest:stamp,revision:contextRevision ?? 0,
            removing:false,pending:[.init(generation:account.generation,legacy:false)],
            results:[.init(connection:account.id,provider:"notRequested")]))
        return id
    }
}

extension HostAccountVault {
    func removeRevoked(_ account: HostAccount, cleanup: UUID?, store: StateStore<ServerState>) async throws {
        guard let cleanup else { return try remove(account.generation) }
        try await store.update { state in
            let receipt = try state.cleanRetirement(cleanup,vault:self)
            if receipt.pending.isEmpty { state.accountRetirements?[cleanup] = nil }
        }
    }
}
