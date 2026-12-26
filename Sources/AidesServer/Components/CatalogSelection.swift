import AidesCore
import Foundation
import Vapor

/// The install request names one delivery channel. Official entries are compared
/// in full, including all declarations the user saw before confirmation.
struct ComponentInstallSource: Sendable {
    let batch: LocalImport
    let origin: ComponentOrigin?
    let catalog: OfficialCatalog?

    func checkCommit(_ request: CJ, state: ServerState, tx: StoreTransaction) throws {
        guard let catalog else { return }
        try catalog.checkTime()
        guard try OfficialCatalog.accepted(tx) == catalog.stamp,
              request["workspaceID"]?.uuid == state.workspaceID,
              let entry = request["catalogEntry"], catalog.entries.contains(entry) else { throw OfficialCatalog.changed }
        try CatalogSelection(entry: entry, in: state).checkTarget(request)
    }
}

struct CatalogSelection: Sendable {
    let entry: CJ
    let existing: InstalledComponent?
    let status: String

    init(entry: CJ, in state: ServerState, damaged: Set<String> = [], client: CJ? = nil) {
        self.entry = entry
        let matches = (state.installed ?? [:]).values.filter { item in
            guard let source = item.github else { return false }
            return source.repositoryID == entry["repositoryID"]?.intValue ||
                (source.official && item.manifest.id == entry["id"]?.text)
        }
        existing = matches.first
        // Old clients can still use entries without host adapters. The host
        // update coordinator has no paired client and checks its own ABI.
        let requiresHost = entry["capabilities"]?.list.contains { $0["adapter"] == .string("host") } == true
        if requiresHost, let client, !HostCapability.allCases.contains(where: {
            client["hostCapabilities"]?[$0.rawValue] == .int(HostCapability.version)
        }) {
            status = "incompatible"
        } else if (try? PackageContract.supports(entry["minAidesVersion"]?.text ?? "")) != true {
            status = "incompatible"
        } else if let item = existing {
            guard matches.count == 1, let previous = item.github, previous.official,
                  previous.repositoryID == entry["repositoryID"]?.intValue, item.manifest.id == entry["id"]?.text,
                  previous.version == item.manifest.version, previous.digest == item.digest,
                  item.generation != nil, item.installation != nil else { status = "blocked"; return }
            let version = entry["version"]?.text ?? ""
            if previous.version == version {
                if previous.digest != entry["digest"]?.text { status = "blocked" }
                else { status = damaged.contains(item.storageKey) ? "repair" : "installed" }
            } else {
                status = (try? PackageContract.precedes(previous.version, version)) == true ? "available" : "blocked"
            }
        } else { status = "installable" }
    }

    var projection: CJ {
        var result: [String:CJ] = ["status": .string(status)]
        result["installation"] = existing?.installation.map(CJ.id)
        result["generation"] = existing?.generation.map(CJ.id)
        return .object(result)
    }

    func checkTarget(_ request: CJ) throws {
        guard status != "incompatible", status != "blocked",
              request["installation"] == existing?.installation.map(CJ.id),
              request["generation"] == existing?.generation.map(CJ.id) else { throw OfficialCatalog.changed }
    }
}

extension OperationGateway {
    func prepareInstallation(_ request: CJ, service: AidesService, scope: OperationScope, state: ServerState,
                             distribution: ComponentDistribution) async throws -> ComponentInstallSource {
        let common = "action revision installation"
        if request["installation"] != nil { _ = try request.identifier("installation") }
        if request["delivery"] == .string("registry") {
            try request.fields(common + " delivery workspaceID deviceID generation catalogEntry catalogRevision registryVersion hostCapabilities", "registry")
            guard request["registryVersion"] == nil || request["registryVersion"] == .int(OfficialCatalog.channel.rawValue),
                  request["workspaceID"]?.uuid == scope.workspace, request["deviceID"]?.uuid == scope.device,
                  let reviewed = request["catalogEntry"], let revision = request["catalogRevision"]?.intValue, revision > 0
            else { throw OfficialCatalog.changed }
            let first = try await currentCatalog(service, scope: scope, distribution: distribution)
            guard first.stamp.revision >= revision, let entry = first.entries.first(where: { $0 == reviewed }) else { throw OfficialCatalog.changed }
            try CatalogSelection(entry: entry, in: state, client: request).checkTarget(request)
            let (package, origin) = try await distribution.download(entry, advertised: request["hostCapabilities"]) {
                // A missing service disables that integration alone. Installing a
                // verified package does not confer trust on any of its endpoints.
                _ = await distribution.refreshOAuth(service, scope: scope)
                try Task.checkCancellation()
            }
            // The entry may be withdrawn while the archive is in flight. A renewal
            // or a change to another entry is fine if this exact choice remains.
            let current = try await currentCatalog(service, scope: scope, distribution: distribution)
            guard current.entries.contains(entry) else { throw OfficialCatalog.changed }
            return ComponentInstallSource(batch: package, origin: origin, catalog: current)
        }
        #if DEBUG
        guard registry.testImports else { throw Abort(.forbidden) }
        let batch: LocalImport
        if let token = request["token"]?.uuid {
            try request.fields(common + " token hostCapabilities", "stage")
            batch = try registry.staged(token)
        } else if let zip = request["zip"]?.stringValue, let bytes = Data(base64Encoded: zip) {
            try request.fields(common + " zip hostCapabilities", "zip")
            batch = try ComponentArchive.unpack(bytes)
        } else { throw Abort(.badRequest) }
        return ComponentInstallSource(batch: batch, origin: nil, catalog: nil)
        #else
        throw Abort(.forbidden)
        #endif
    }
}
