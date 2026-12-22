import AidesCore
import Foundation

/// Dedicated SQLite row. Updating the signed snapshot and anti-rollback marker
/// is atomic and never rewrites the transcript or changes the edit revision.
extension OfficialCatalog {
    static func accepted(_ tx: StoreTransaction) throws -> Stamp? {
        guard let bytes = try tx.rows("SELECT stamp FROM signed_catalog_v2 WHERE id = 1").first else { return nil }
        return try JSONDecoder().decode(Stamp.self, from: bytes)
    }

    func accept(_ bytes: Data, in tx: StoreTransaction) throws {
        guard stamp.schemaVersion == Self.channel else { throw Self.invalid }
        try tx.write("""
            CREATE TABLE IF NOT EXISTS signed_catalog_v2 (
                id INTEGER PRIMARY KEY CHECK (id = 1), stamp BLOB NOT NULL, envelope BLOB NOT NULL
            )
            """)
        let previous = try Self.accepted(tx)
        try stamp.validate(after: previous)
        try checkTime()
        if previous == stamp,
           try tx.rows("SELECT envelope FROM signed_catalog_v2 WHERE id = 1").first == bytes { return }
        try tx.write("INSERT OR REPLACE INTO signed_catalog_v2(id, stamp, envelope) VALUES(1, ?, ?)",
                     [.blob(try JSONEncoder().encode(stamp)), .blob(bytes)])
    }

    static func cached(in tx: StoreTransaction, keys: [String:String]) throws -> OfficialCatalog {
        guard let bytes = try tx.rows("SELECT envelope FROM signed_catalog_v2 WHERE id = 1").first else { throw invalid }
        let catalog = try OfficialCatalog(bytes, keys: keys)
        guard try accepted(tx) == catalog.stamp else { throw changed }
        return catalog
    }
}

extension OperationGateway {
    func currentCatalog(_ service: AidesService, scope: OperationScope, distribution: ComponentDistribution) async throws -> OfficialCatalog {
        @Sendable func check(_ state: ServerState) throws {
            let principal = try scope.device.map { try policy.page($0, in: state) } ?? policy.componentMaintenance(in: state)
            guard principal == scope else { throw OperationGateway.Denied() }
        }
        try check(await service.store.snapshot())
        let bytes = try await distribution.fetch(OfficialCatalog.url)
        let catalog = try OfficialCatalog(bytes, keys: distribution.keys)
        try await service.store.auxiliary { state, tx in
            try check(state)
            try catalog.accept(bytes, in: tx)
        }
        return catalog
    }

    func officialIndex(_ service: AidesService, scope: OperationScope, distribution: ComponentDistribution, client: CJ) async throws -> CJ {
        guard let device = scope.device else { throw OperationGateway.Denied() }
        let catalog: OfficialCatalog
        let reason: String?
        do {
            catalog = try await currentCatalog(service, scope: scope, distribution: distribution)
            reason = nil
        } catch {
            let failure = (error as? StorageError) ?? StorageError("The official catalog is unavailable. Try again when online.")
            let fallback = try await service.store.inspect { state, tx -> OfficialCatalog? in
                guard try policy.page(device, in: state) == scope else { throw OperationGateway.Denied() }
                return try? OfficialCatalog.cached(in: tx, keys: distribution.keys)
            }
            guard let fallback else { throw failure }
            catalog = fallback
            reason = failure.localizedDescription
        }
        let current = await service.store.snapshot()
        guard try policy.page(device, in: current) == scope else { throw OperationGateway.Denied() }
        let damaged = Set(try inventory(current, device: device).invalid)
        var selections = [String:CJ]()
        for entry in catalog.entries {
            let selection = CatalogSelection(entry: entry, in: current, damaged: damaged, client: client)
            selections[try entry.field("id")] = selection.projection
        }
        let formatter = ISO8601DateFormatter()
        return .object([
            "workspaceID": .id(scope.workspace), "deviceID": .id(device),
            "schemaVersion": .int(1), "registryVersion": .int(catalog.stamp.schemaVersion.rawValue),
            "catalogRevision": .int(catalog.stamp.revision),
            "revision": .int(current.contextRevision ?? 0),
            "issuedAt": .string(formatter.string(from: catalog.issuedAt)),
            "expiresAt": .string(formatter.string(from: catalog.expiresAt)),
            "cached": .bool(reason != nil), "reason": reason.map(CJ.string) ?? .null,
            "entries": .array(catalog.entries), "selections": .object(selections)
        ])
    }
}
