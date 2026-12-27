import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Only file-backed transports. No production keys, public downloads or debug import API.
private struct SignedMirror {
    let folder: URL
    let keys: [String:String]

    init(_ variable: String) throws {
        folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment[variable]))
        keys = try JSONDecoder().decode([String:String].self, from: Data(contentsOf: folder.appending(path: "test-keyring.json")))
    }

    func source(_ stage: String, offline: Bool = false, interrupt: String? = nil, corrupt: String? = nil) -> ComponentDistribution {
        ComponentDistribution(keys: keys) { url in
            if offline { throw URLError(.notConnectedToInternet) }
            let prefix = "https://registry.aides.dev/"
            guard url.hasPrefix(prefix), !url.contains("..") else { throw URLError(.badURL) }
            let path = String(url.dropFirst(prefix.count))
            if let interrupt, path.hasPrefix("packages/\(interrupt)/") { throw URLError(.networkConnectionLost) }
            let file = path == "v2/index.json" ? "v2/\(stage).json" : path
            var data = try Data(contentsOf: folder.appending(path: file))
            if let corrupt, path.hasPrefix("packages/\(corrupt)/"), !data.isEmpty { data[0] ^= 1 }
            return data
        }
    }
}

struct SignedCatalogRecoveryTests {
    private let request = CJ.object(["action":.string("index"), "hostCapabilities":HostCapability.advertisement])

    private func install(_ initial: ComponentDistribution, in f: ComponentUpdateTests.Fixture) async throws -> [CJ] {
        let index = try await f.gateway.manage(request, device:f.device.id, service:f.service, distribution:initial)
        let entries = try #require(index["entries"]?.list)
        try #require(entries.count >= 2)
        for entry in entries {
            var input: [String:CJ] = ["action":.string("install"), "delivery":.string("registry"),
                "catalogEntry":entry, "hostCapabilities":HostCapability.advertisement]
            for field in ["workspaceID","deviceID","catalogRevision","registryVersion"] { input[field] = index[field] }
            input["revision"] = .int(await f.service.store.snapshot().contextRevision ?? 0)
            let receipt = try await f.gateway.manage(.object(input), device:f.device.id, service:f.service, distribution:initial)
            let key = try receipt.field("installation")
            let item = try #require(await f.service.store.snapshot().installed?[key])
            try await f.join(item)
            try #require(item.effectiveUpdatePolicy == "auto")
        }
        return entries
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_UPGRADE_BASELINE"] != nil))
    func newHostMinimumRequiresReviewOfHistoricalReleases() async throws {
        let mirror = try SignedMirror("AIDES_STAGED_CATALOGS")
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let entries = try await install(mirror.source("published"), in:f)
        let before = await f.service.store.snapshot()
        let index = try await f.gateway.manage(request, device:f.device.id, service:f.service, distribution:mirror.source("index"))
        let current = try #require(index["entries"]?.list)
        for old in entries {
            let latest = try #require(current.first { $0["id"] == old["id"] })
            try #require(old["minAidesVersion"] != latest["minAidesVersion"])
        }
        let review = try await f.service.componentUpdates.scan(.periodic, service:f.service, gateway:f.gateway,
                                                               distribution:mirror.source("index"))
        #expect(review.count == entries.count && review.allSatisfy { $0["status"] == .string("review") })
        let after = await f.service.store.snapshot()
        #expect(before.componentMembership == after.componentMembership && before.contextRevision == after.contextRevision)
        for item in (before.installed ?? [:]).values {
            #expect(after.installed?[item.storageKey]?.generation == item.generation)
            try f.gateway.registry.verifyContents(item)
        }
        print("Signed historical packages awaiting review: \(review.count)")
    }

    // Point the baseline at a smaller previous catalog, or at the entire
    // current catalog to exercise every package through the same host scan.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_UPGRADE_BASELINE"] != nil))
    func hostRecoveryPreservesPausedInstallationsWithoutAPairedClient() async throws {
        let previous = try SignedMirror("AIDES_UPGRADE_BASELINE")
        let current = try SignedMirror("AIDES_STAGED_CATALOGS")
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let initial = previous.source("index")
        let entries = try await install(initial, in:f)
        try await f.migrateLegacyPause(in: f.area.id)
        let interruptedID = try entries[0].field("id")
        _ = try await f.service.revoke(f.device.id)
        let service = try await AidesService(host:f.service.host)
        let before = await service.store.snapshot()
        let installed = try #require(before.installed)
        try #require(installed.count == entries.count && before.app.devices.isEmpty && before.tokenOwners.isEmpty)
        let disabled = try #require(before.components.activationChoices)
        try #require(!disabled.isEmpty && disabled.allSatisfy { !$0.enabled })
        await #expect(throws:(any Error).self) {
            try await f.gateway.manage(request, device:f.device.id, service:service, distribution:initial)
        }

        let offline = try await service.componentUpdates.scan(.periodic, service:service, gateway:f.gateway,
                                                              distribution:previous.source("index", offline:true))
        #expect(offline.count == entries.count && offline.allSatisfy { $0["status"] == .string("unavailable") })
        let interrupted = try await service.componentUpdates.scan(.online, service:service, gateway:f.gateway,
                                                                  distribution:current.source("patch", interrupt:interruptedID))
        let partial = await service.store.snapshot()
        let unchanged = try #require(installed.values.first { $0.manifest.id == interruptedID })
        #expect(partial.installed?[unchanged.storageKey]?.generation == unchanged.generation)
        try f.gateway.registry.verifyContents(unchanged)
        #expect(interrupted.first { $0["installation"] == .string(unchanged.storageKey) }?["status"] == .string("unavailable"))
        #expect(interrupted.filter { $0["status"] == .string("installed") }.count == entries.count - 1)
        let recovered = try await service.componentUpdates.scan(.online, service:service, gateway:f.gateway,
                                                                distribution:current.source("patch"))
        try #require(recovered.count == 1)
        #expect(recovered[0]["installation"] == .string(unchanged.storageKey) && recovered[0]["status"] == .string("installed"))
        let reopened = try await AidesService(host:f.service.host)
        let after = await reopened.store.snapshot()
        #expect(after.app.devices.isEmpty && after.tokenOwners.isEmpty)
        #expect(after.componentMembership == before.componentMembership && after.componentsEnabled(f.area.id))
        #expect(try TaskBasis.fingerprint(after.components.activationChoices) == TaskBasis.fingerprint(disabled))
        #expect(after.components.pauseMigrationNotices == before.components.pauseMigrationNotices)
        #expect(after.bindings?.isEmpty != false && after.components.connections.isEmpty)
        #expect(after.installed?.count == installed.count)
        let peer = try await reopened.pair(code:reopened.host.createInvite(), name:"Returning client")
        let stale = try await f.gateway.manage(request, device:peer.deviceID, service:reopened, distribution:current.source("index"))
        #expect(stale["cached"] == .bool(true))
        let catalog = try await f.gateway.manage(request, device:peer.deviceID, service:reopened, distribution:current.source("patch"))
        try #require(catalog["cached"] == .bool(false) && stale["catalogRevision"] == catalog["catalogRevision"])
        let expanded = try #require(catalog["entries"]?.list)
        for (key, old) in installed {
            let item = try #require(after.installed?[key])
            let match = try #require(expanded.first { $0["id"] == .string(old.manifest.id) })
            #expect(item.installation == old.installation && item.github?.repositoryID == old.github?.repositoryID)
            #expect(item.generation != old.generation && item.executionGeneration == old.generation)
            #expect(item.digest != old.digest && item.digest == match["digest"]?.text)
            #expect(item.effectiveUpdatePolicy == "auto" && item.manifest.version == match["version"]?.text)
            #expect(item.hashes.contains { $0.key.hasPrefix("locales/") && old.hashes[$0.key] != $0.value })
            #expect(catalog["selections"]?[old.manifest.id]?["status"] == .string("installed"))
            if key != unchanged.storageKey { #expect(partial.installed?[key]?.generation == item.generation) }
            try f.gateway.registry.verifyContents(item)
        }
        for entry in expanded {
            let id = try entry.field("id")
            let status = installed.values.contains { $0.manifest.id == id } ? "installed" : "installable"
            #expect(catalog["selections"]?[id]?["status"] == .string(status))
        }
        let fresh = try await f.gateway.checkUpdates(device:peer.deviceID, service:reopened,
                                                      distribution:current.source("patch"), fresh:true)
        let rows = try #require(fresh["updates"]?.list)
        #expect(rows.count == installed.count && rows.allSatisfy { $0["status"] == .string("current") })
        print("Signed host update: \(installed.count) recovered, \(expanded.count) visible, 1 interrupted and retried")
    }
}

extension SignedCatalogRecoveryTests {
    /// The mirror contains the last released packages (baseline), the candidate
    /// (index), a bad signature, and a second valid envelope at the same revision.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CANDIDATE_MIRROR"] != nil))
    func signedReleaseRejectsStaleAndCorruptCandidates() async throws {
        let mirror = try SignedMirror("AIDES_CANDIDATE_MIRROR")
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        func index(_ source: ComponentDistribution) async throws -> CJ {
            try await f.gateway.manage(request, device:f.device.id, service:f.service, distribution:source)
        }
        await #expect(throws:(any Error).self) { try await index(mirror.source("tampered")) }
        let released = try await install(mirror.source("baseline"), in:f)
        let initial = try #require(await f.service.store.snapshot().installed)
        let candidate = mirror.source("index")
        let current = try await index(candidate)
        try #require(current["cached"] == .bool(false))
        for rejected in [mirror.source("baseline"), mirror.source("conflict"),
                         mirror.source("tampered"), mirror.source("index", offline:true)] {
            let cached = try await index(rejected)
            #expect(cached["cached"] == .bool(true))
            #expect(cached["entries"] == current["entries"])
            #expect(cached["catalogRevision"] == current["catalogRevision"])
        }
        let entries = try #require(current["entries"]?.list)
        let ids = Set(entries.compactMap { $0["id"]?.stringValue })
        try #require(ids.count == entries.count && Set(released.compactMap { $0["id"]?.stringValue }).isSubset(of:ids))
        var added = 0, retained = 0, changed = 0, rejected = 0
        let older = HostCapability.capabilities(for:"0.8.0")
        for entry in entries {
            let id = try entry.field("id")
            let old = initial.values.first { $0.manifest.id == id }
            let target = try #require(current["selections"]?[id])
            if let old, old.digest == entry["digest"]?.text {
                #expect(target["status"] == .string("installed"))
                retained += 1
                continue
            }
            let expected = old == nil ? "installable" : "available"
            try #require(target["status"] == .string(expected), "Unexpected selection for \(id)")
            var input: [String:CJ] = ["action":.string("install"), "delivery":.string("registry"),
                "catalogEntry":entry, "hostCapabilities":HostCapability.advertisement]
            for field in ["workspaceID","deviceID","catalogRevision","registryVersion"] { input[field] = current[field] }
            for field in ["installation","generation"] { input[field] = target[field] }
            input["revision"] = .int(await f.service.store.snapshot().contextRevision ?? 0)
            let choice = CJ.object(input)
            await #expect(throws:(any Error).self) {
                try await f.gateway.manage(choice, device:f.device.id, service:f.service,
                                           distribution:mirror.source("index", corrupt:id))
            }
            let afterDamage = await f.service.store.snapshot()
            #expect(afterDamage.contextRevision == input["revision"]?.intValue)
            if let old {
                #expect(afterDamage.installed?[old.storageKey]?.generation == old.generation)
                try f.gateway.registry.verifyContents(old)
            }
            let (package, _) = try await candidate.download(entry, advertised:HostCapability.advertisement)
            let (manifest, definitions) = try PackageContract(files:package.files).validate()
            let wire = InstalledComponent.hostRequirements(manifest, definitions:definitions)
            if !HostCapability.accepts(wire, advertised:older) {
                input["hostCapabilities"] = older
                let legacyChoice = CJ.object(input)
                await #expect(throws: StorageError.self) {
                    try await f.gateway.manage(legacyChoice, device:f.device.id, service:f.service, distribution:candidate)
                }
                let denied = await f.service.store.snapshot()
                #expect(denied.contextRevision == afterDamage.contextRevision)
                #expect(denied.installed?.count == afterDamage.installed?.count)
                rejected += 1
            }
            let result = try await f.gateway.manage(choice, device:f.device.id, service:f.service, distribution:candidate)
            let key = try result.field("installation")
            let item = try #require(await f.service.store.snapshot().installed?[key])
            if let old {
                #expect(old.storageKey == item.storageKey && old.generation != item.generation)
                #expect(old.github?.repositoryID == item.github?.repositoryID)
                changed += 1
            } else {
                try await f.join(item)
                added += 1
            }
            #expect(item.digest == entry["digest"]?.text)
            try f.gateway.registry.verifyContents(item)
            #expect(item.hostRequirements == wire)
        }
        let final = await f.service.store.snapshot()
        try #require(final.installed?.count == entries.count)
        #expect(final.componentMembership[f.area.id]?.count == entries.count)
        #expect(final.bindings?.isEmpty != false && final.components.connections.isEmpty)
        #expect(changed > 0 && added > 0 && rejected > 0)
        print("Signed release upgrade: \(retained) unchanged, \(changed) replaced, \(added) new, \(rejected) rejected by older ABI")
    }
}

extension SignedCatalogRecoveryTests {
    /// Use a real released dataset connector. The candidate adds a separate
    /// device-backed source and must never inherit the local grant.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CANDIDATE_MIRROR"] != nil))
    func changedPermissionsRequireReviewAndUninstallRetainsIndependentRecords() async throws {
        let mirror = try SignedMirror("AIDES_CANDIDATE_MIRROR")
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        func calendar(_ source: ComponentDistribution, advertised: CJ = HostCapability.advertisement) async throws -> InstalledComponent {
            let index = try await f.gateway.manage(request, device:f.device.id, service:f.service, distribution:source)
            let entry = try #require(index["entries"]?.list.first { $0["id"] == .string("calendar") })
            let target = try #require(index["selections"]?["calendar"])
            var input: [String:CJ] = ["action":.string("install"), "delivery":.string("registry"),
                "catalogEntry":entry, "hostCapabilities":advertised]
            for field in ["workspaceID","revision","deviceID","catalogRevision","registryVersion"] { input[field] = index[field] }
            for field in ["installation","generation"] { input[field] = target[field] }
            let result = try await f.gateway.manage(.object(input), device:f.device.id, service:f.service, distribution:source)
            let key = try result.field("installation")
            return try #require(await f.service.store.snapshot().installed?[key])
        }
        let old = try await calendar(mirror.source("baseline"))
        let installation = CJ.string(old.storageKey)
        let area = CJ.id(f.area.id)
        let set = try await f.perform("createDataset", ["installation":installation, "area":area,
            "entry":.string("calendar"), "schema":.string("calendar"), "name":.string("Independent records")])
        let id = try set.identifier("dataset")
        let row = CJ.object(["id":.string("synthetic"), "date":.string("2027-01-02"), "title":.string("Fixture"),
                             "time":.string("08:00"), "timeZone":.string("UTC")])
        try await f.service.store.update { state in
            state.components.datasets[id]?.records["events"] = [row]
            try state.components.datasets[id]?.validate()
        }
        let fields: [String:CJ] = ["installation":installation, "area":area, "dataset":.id(id),
            "kind":.string("connector"), "entry":.string("calendar"), "operations":.array([.string("list")])]
        func bind(_ fields:[String:CJ]) async throws {
            try await f.perform("bind", ["binding":.object(fields), "hostCapabilities":HostCapability.advertisement])
        }
        await #expect(throws:(any Error).self) { try await bind(fields) }
        try await f.join(old)
        try await bind(fields)
        let before = await f.service.store.snapshot()
        let first = try #require(before.bindings?.first)
        var active = try before.activeBinding(first.id)
        for enabled in [false,true] {
            var edit = fields
            edit["id"] = .id(active.id)
            edit["version"] = .int(active.version)
            edit["enabled"] = .bool(enabled)
            try await bind(edit)
            let snapshot = await f.service.store.snapshot()
            #expect(((try? snapshot.activeBinding(active.id)) != nil) == enabled)
            let updated = try #require(snapshot.bindings?.first { $0.id == first.id })
            #expect(updated.version > active.version && updated.generation != active.generation)
            active = updated
        }
        let source = mirror.source("index")
        let rows = try await f.service.componentUpdates.scan(.periodic, service:f.service, gateway:f.gateway,
                                                             distribution:source)
        try #require(rows.count == 1 && rows[0]["status"] == .string("review"))
        await #expect(throws: StorageError.self) {
            try await calendar(source, advertised:HostCapability.capabilities(for:"0.8.0"))
        }
        let pending = await f.service.store.snapshot()
        #expect(pending.installed?[old.storageKey]?.generation == old.generation)
        #expect(try pending.activeBinding(active.id).generation == active.generation)
        let new = try await calendar(source)
        let updated = await f.service.store.snapshot()
        try #require(new.installation == old.installation && new.generation != old.generation)
        try #require(new.hostRequirements["apple"] == .int(1))
        let revoked = try #require(updated.bindings?.first)
        #expect(!revoked.enabled && !revoked.eligible && revoked.generation != active.generation)
        #expect(throws:(any Error).self) { try updated.activeBinding(active.id) }
        var grants = fields
        grants["id"] = .id(active.id)
        grants["version"] = .int(active.version)
        await #expect(throws:(any Error).self) { try await bind(grants) }
        await #expect(throws:(any Error).self) {
            try await bind(["installation":installation, "area":area, "kind":.string("connector"),
                            "entry":.string("applecalendar"), "operations":.array([.string("list")])])
        }
        grants["version"] = .int(revoked.version)
        try await bind(grants)
        let rebound = await f.service.store.snapshot()
        #expect(try rebound.activeBinding(active.id).generation != revoked.generation)
        #expect(rebound.bindings?.count == 1 && rebound.components.settings[active.id]?["apple"] == nil)
        try await f.perform("uninstall", ["installation":installation])
        let persisted = try #require(try StateStore<ServerState>.readExisting(directory:f.service.host.directory))
        #expect(persisted.installed?.isEmpty != false && persisted.bindings?.isEmpty != false)
        #expect(persisted.componentMembership[f.area.id]?.isEmpty != false)
        #expect(persisted.components.datasets[id]?.manager == nil)
        #expect(persisted.components.datasets[id]?.records["events"] == [row])
        let exported = try await f.perform("export", ["dataset":.id(id), "area":area])
        #expect(exported["data"]?["records"]?["events"] == .array([row]))
    }
}
