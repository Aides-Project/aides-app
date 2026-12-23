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

    func source(_ stage: String, offline: Bool = false, interrupt: String? = nil) -> ComponentDistribution {
        ComponentDistribution(keys: keys) { url in
            if offline { throw URLError(.notConnectedToInternet) }
            let prefix = "https://registry.aides.dev/"
            guard url.hasPrefix(prefix), !url.contains("..") else { throw URLError(.badURL) }
            let path = String(url.dropFirst(prefix.count))
            if let interrupt, path.hasPrefix("packages/\(interrupt)/") { throw URLError(.networkConnectionLost) }
            let file = path == "v2/index.json" ? "v2/\(stage).json" : path
            return try Data(contentsOf: folder.appending(path: file))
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
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        try await f.perform("areaEnabled", ["workspaceID":.id(workspace),
            "area":.id(f.area.id), "enabled":.bool(false)])
        let interruptedID = try entries[0].field("id")
        _ = try await f.service.revoke(f.device.id)
        let service = try await AidesService(host:f.service.host)
        let before = await service.store.snapshot()
        let installed = try #require(before.installed)
        try #require(installed.count == entries.count && before.app.devices.isEmpty && before.tokenOwners.isEmpty)
        try #require(!before.componentsEnabled(f.area.id))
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
        #expect(after.componentMembership == before.componentMembership && !after.componentsEnabled(f.area.id))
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
