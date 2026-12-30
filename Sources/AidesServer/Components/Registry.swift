import AidesCore
import Darwin
import Foundation
import Vapor

struct InstalledComponent: Codable, Sendable {
    let manifest: ComponentManifest
    let source: String
    let hashes: [String: String]
    var generation: UUID? = UUID()
    var installation: UUID?
    var github: ComponentOrigin?
    var digest: String?
    var definitions: [String:CJ]?
    var updatePolicy: String?
    var effectiveUpdatePolicy: String { updatePolicy ?? (github?.official == true ? "auto" : "notify") }

    // A validated presentation-only change has a fresh directory and locale
    // cache key, but does not invalidate (or renew) an existing automation lock.
    var executionGeneration: UUID?
    var storageKey: String { installation?.uuidString ?? "" }
    var directoryName: String { storageKey + "-" + (generation?.uuidString ?? "") }
    func verifiedLegacyIcon(in registry: ComponentRegistry) -> String? {
        guard definitions != nil, !Task.isCancelled,
              let bytes = try? ComponentRead.entry(self, path: "component.json", registry: registry),
              let raw = try? PackageJSON.decode(bytes, path: "component.json"),
              raw["id"]?.stringValue == manifest.id, raw["version"]?.stringValue == manifest.version
        else { return nil }
        return raw["icon"]?.stringValue
    }

    func definition(_ binding:ComponentBinding) -> CJ? {
        guard let entry = manifest.entries.first(where: { $0.0 == binding.kind && $0.1.id == binding.entry }) else { return nil }
        return definitions?[entry.1.entry]
    }
}

struct ComponentOrigin: Codable, Sendable {
    let repository: String
    let ownerID: Int
    let repositoryID: Int
    let version: String
    let digest: String
    var official: Bool { ownerID == OfficialCatalog.ownerID }
    var retired: Bool { ComponentRetirement.applies(ownerID: ownerID, repositoryID: repositoryID) }
    var acceptsUpdates: Bool { official && !retired }
}

struct ComponentRegistry: Sendable {
    let workspace: URL
    #if DEBUG
    var testImports = false
    #endif
    var onDocumentRead: (@Sendable (UUID) -> Void)?
    var onPackageRead: (@Sendable (String) -> Void)?
    var onOperation: (@Sendable (OperationAudit) -> Void)?
    var root: URL { workspace.appending(path: "Components") }
    var data: URL { workspace.appending(path: "Context") }

    func verifyContents(_ record:InstalledComponent) throws {
        guard record.definitions != nil else { throw Abort(.conflict,reason:"Reinstall a verified component first.") }
        for path in record.hashes.keys {
            try Task.checkCancellation()
            _ = try ComponentRead.entry(record,path:path,registry:self)
        }
    }

    /// Publish into a fresh generation. SQLite is the only active pointer.
    /// An interrupted update leaves an unreferenced copy, never a torn installation.
    @discardableResult
    func install(_ package: LocalImport, state: inout ServerState, using grant: borrowing ComponentAdministration,
                 replacing: UUID? = nil, origin: ComponentOrigin? = nil, automatic: Bool = false,
                 advertised: CJ? = nil) throws -> InstalledComponent {
        try grant.check(self, in: state)
        guard origin?.retired != true,
              replacing.flatMap({ state.installed?[$0.uuidString]?.github })?.retired != true
        else { throw Abort(.forbidden) }
        let (manifest, definitions) = try PackageContract(files: package.files).validate()
        // The catalog does not carry profiles. Recompute the exact requirements
        // from the verified archive before publishing any generation, including
        // debug imports. Only the host's automatic updater has no remote peer.
        let required = InstalledComponent.hostRequirements(manifest, definitions: definitions)
        if required[HostCapability.ecosystemServices] != nil {
            guard HostCapability.accepts(required, advertised: HostCapability.advertisement),
                  automatic || HostCapability.accepts(required, advertised: advertised) else {
                throw StorageError("This page requires a newer Aides client.")
            }
        }
        let previous = state.installed?[replacing?.uuidString ?? ""]
        let gateway = OperationGateway(registry: self)
        if automatic {
            guard let previous, origin?.official == true,
                  gateway.automaticReplacementAllowed(previous, batch: package, in: state)
            else { throw OperationGateway.AutomaticReviewRequired() }
        }
        if replacing != nil {
            guard let previous, previous.manifest.id == manifest.id,
                  previous.github?.repositoryID == origin?.repositoryID, previous.github?.ownerID == origin?.ownerID else {
                throw Abort(.conflict,reason:"Installation or repository identity changed.")
            }
            for entry in manifest.connectors ?? [] {
                guard let oldEntry = previous.manifest.connectors?.first(where:{ $0.id == entry.id }),
                      let prior = previous.definitions?[oldEntry.entry], let updated = definitions[entry.entry] else { continue }
                try PackageSchema.checkReplacement(from:prior, to:updated)
            }
        }
        if let origin {
            guard origin.version == manifest.version, origin.digest == package.source,
                  !(state.installed ?? [:]).values.contains(where: {
                      $0.github?.repositoryID == origin.repositoryID && $0.installation != replacing
                  }) else { throw Abort(.conflict) }
            if let previous {
                if previous.manifest.version == manifest.version {
                    guard previous.digest == origin.digest else { throw Abort(.conflict,reason:"Release content changed.") }
                    if (try? LocalImport(at:root.appending(path:previous.directoryName)).files.mapValues(LocalImport.digest)) == previous.hashes { return previous }
                } else {
                    guard try PackageContract.precedes(previous.manifest.version, manifest.version) else { throw Abort(.conflict) }
                }
            }
        }
        let preservesGrants = automatic || previous.map {
            origin?.official == true && gateway.presentationReplacement($0, batch: package, in: state)
        } == true
        let hashes = package.files.mapValues(LocalImport.digest)
        let digest = try origin?.digest ?? TaskBasis.fingerprint(hashes)
        let record = InstalledComponent(manifest:manifest,source:package.source,hashes:hashes,
            installation:replacing ?? UUID(),github:origin,digest:digest,definitions:definitions,
            updatePolicy:previous?.updatePolicy ?? (origin?.official == true ? "auto" : nil),
            executionGeneration: preservesGrants ? (previous?.executionGeneration ?? previous?.generation) : nil)
        let id = record.storageKey
        try LocalImport.makeDirectory(root)
        let stage = root.appending(path: ".install-" + UUID().uuidString)
        try LocalImport.makeDirectory(stage)
        defer { try? FileManager.default.removeItem(at: stage) }
        for (path, bytes) in package.files {
            let target = stage.appending(path: path)
            try LocalImport.makeDirectory(target.deletingLastPathComponent())
            try bytes.write(to: target, options: .withoutOverwriting)
        }
        guard try LocalImport(at:stage).files == package.files else { throw Abort(.badRequest) }
        try grant.check(self,in:state)
        try FileManager.default.moveItem(at: stage, to: root.appending(path:record.directoryName))
        try grant.check(self, in: state)
        if state.installed == nil { state.installed = [:] }
        state.installed?[id] = record
        if preservesGrants { return record }
        if let previous {
            try state.prepareActivationUpgrade(from: previous, to: record)
        }
        for i in (state.bindings ?? []).indices where state.bindings?[i].component == id {
            if let binding = state.bindings?[i] { state.retireSyncs(binding: binding.id) }
            state.bindings?[i].enabled = false
            state.bindings?[i].eligible = false
            state.bindings?[i].version += 1
            state.bindings?[i].generation = UUID()
        }
        return record
    }

}

extension ServerState {
    mutating func bind(_ proposal: ComponentBinding, reservedGeneration: UUID? = nil) throws {
        try requireArea(proposal.area)
        guard let package = installed?[proposal.component],
              let (_, entry) = package.manifest.entries.first(where: { $0.0 == proposal.kind && $0.1.id == proposal.entry }),
              package.storageKey == proposal.component, package.definitions != nil,
              proposal.projects.allSatisfy({ id in app.projects.contains { $0.id == id && $0.areaID == proposal.area } })
        else { throw Abort(.badRequest) }
        var all = bindings ?? []
        let existing = all.first { $0.id == proposal.id || (proposal.kind == .skill && $0.area == proposal.area && $0.component == proposal.component &&
            $0.kind == proposal.kind && $0.entry == proposal.entry) }
        if package.github?.retired == true {
            guard let existing, existing.enabled, !proposal.enabled, existing.manual == proposal.manual,
                  existing.eligible == proposal.eligible, existing.projects == proposal.projects else { throw Abort(.forbidden) }
        }
        if let old = existing {
            guard old.area == proposal.area, old.component == proposal.component, old.id == proposal.id,
                  old.kind == proposal.kind, old.entry == proposal.entry, old.version == proposal.version else { throw Abort(.conflict) }
            // Project widgets have no Dashboard placement. Moving one into
            // an Area would masquerade as a visible pre-layout card, and the
            // reverse would strand a hidden card outside the layout editor.
            if old.kind == .widget, old.projects.isEmpty != proposal.projects.isEmpty {
                throw Abort(.conflict, reason: "Create a separate widget binding for the new scope.")
            }
        }
        if existing != nil {
            revokeFileLocations([proposal.id])
            retireSyncs(binding: proposal.id, editingBinding: true)
        }
        var binding = proposal
        binding.version = (existing?.version ?? 0) + 1
        binding.generation = reservedGeneration ?? UUID()
        if binding.kind == .skill && (entry.description ?? "").isEmpty { binding.manual = true }
        all.removeAll { $0.id == binding.id }
        bindings = all + [binding]
    }
}

extension ComponentRegistry {
    func bootstrap(_ store: StateStore<ServerState>) async throws {
        await store.restoreOAuthSnapshot()
        try await OperationGateway(registry: self).bootstrap(store)
    }
}
