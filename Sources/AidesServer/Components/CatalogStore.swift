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
        await service.center.record(catalog.stamp)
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
        let checkedAt = await service.center.checkedAt(catalog.stamp)
        return .object([
            "centerVersion": .int(1), "artworkVersion": .int(1),
            "checkedAt": checkedAt.map { .string(formatter.string(from: $0)) } ?? .null,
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

extension OperationGateway {
    /// No network authority crosses this boundary. A client can ask only for a
    /// named field of an already projected entry on this paired workspace.
    func centerContent(_ request: CJ, service: AidesService, scope: OperationScope,
                       distribution: ComponentDistribution) async throws -> CJ {
        guard let device = scope.device, request["workspaceID"] == nil || request["workspaceID"]?.uuid == scope.workspace,
              let locale = request["locale"]?.stringValue, ["en","zh"].contains(locale),
              let kind = request["kind"]?.stringValue
        else { throw OperationGateway.Denied() }
        let common = "action workspaceID kind locale"
        let file = common + " component sha256"
        switch kind {
        case "index", "artworkIndex": try request.fields(common, "center")
        case "detail": try request.fields(file, "center")
        case "asset": try request.fields(file + " asset scale", "center")
        case "artworkAsset": try request.fields(file + " asset scale png", "center")
        default: throw OperationGateway.Denied()
        }
        if kind == "artworkIndex" || kind == "artworkAsset" {
            guard request["workspaceID"]?.uuid == scope.workspace else { throw OperationGateway.Denied() }
        }
        try Task.checkCancellation()
        @Sendable func authorize(_ stamp: OfficialCatalog.Stamp, reply: CenterStore.Reply? = nil) async throws {
            try Task.checkCancellation()
            try await service.store.inspect { current, tx in
                guard try policy.page(device, in:current) == scope, try OfficialCatalog.accepted(tx) == stamp
                else { throw OperationGateway.Denied() }
                try reply?.validate()
            }
        }
        let stamp: OfficialCatalog.Stamp
        let reply: CenterStore.Reply
        if kind == "index" {
            let catalog = try await service.store.inspect { current, tx in
                guard try policy.page(device, in:current) == scope else { throw OperationGateway.Denied() }
                return try OfficialCatalog.cached(in:tx, keys:distribution.keys)
            }
            stamp = catalog.stamp
            reply = try await service.center.index(locale:locale, catalog:catalog)
        } else {
            stamp = try await service.store.inspect { current, tx in
                guard try policy.page(device, in:current) == scope, let stamp = try OfficialCatalog.accepted(tx)
                else { throw OperationGateway.Denied() }
                return stamp
            }
            if kind == "artworkIndex" {
                reply = try await service.center.artworkIndex(locale:locale, stamp:stamp)
            } else {
                reply = try await service.center.resource(request, locale:locale, stamp:stamp) {
                    try await authorize(stamp)
                }
            }
        }
        // A withdrawal, catalog replacement or pairing revocation during an
        // in-flight transfer also invalidates a previously valid response.
        try await authorize(stamp, reply:reply)
        return .object(["workspaceID":.id(scope.workspace), "catalogRevision":.int(stamp.revision),
                        "content":reply.content, "cached":.bool(reply.cached),
                        "checkedAt":.string(ISO8601DateFormatter().string(from:reply.time))])
    }
}
