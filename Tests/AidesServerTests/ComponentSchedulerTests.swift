import AidesCore
import Foundation
import Network
import Testing
@testable import AidesServer

extension ComponentUpdateTests.Fixture {
    /// Model the upgrade of an existing installation. New-format stores
    /// must only commit the migrated per-feature choices, never an old switch.
    func migrateLegacyPause(in target: UUID) async throws {
        try await service.store.update { state in
            let members = try #require(state.componentMembership[target])
            state.components.pausedAreas = [target]
            let migrated = try state.migratePausedComponents(registry: gateway.registry)
            try #require(migrated && state.components.pausedAreas == nil)
            try #require(state.componentMembership[target] == members)
            for key in members {
                let choices = state.components.activationChoices?.filter {
                    $0.area == target && $0.installation.uuidString == key
                }
                try #require(choices?.isEmpty == false && choices?.allSatisfy { !$0.enabled } == true)
            }
        }
    }
}

struct ComponentSchedulerTests {
    typealias Fixture = ComponentUpdateTests.Fixture

    @Test func manualCheckBypassesCacheWithoutGrantingAnInstallation() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let item = try await f.install("Aides-Project/comp-writing")
        let catalog = try await f.perform("catalog")
        #expect(catalog["installations"]?.list.first?["updatePolicy"] == .string("auto"))
        let request: [String:CJ] = ["fresh":.bool(true), "workspaceID":try #require(catalog["workspaceID"])]
        try await f.perform("policy", ["installation":.string(item.storageKey), "updatePolicy":.string("manual")])
        let prior = await f.remote.requests.count
        let cached: [String:CJ] = ["cachedOnly":.bool(true), "workspaceID":try #require(catalog["workspaceID"])]
        #expect(try await f.check().isEmpty)
        #expect(try await f.perform("updates", cached)["updates"]?.list.isEmpty == true)
        #expect(await f.remote.requests.count == prior)
        let current = try await f.perform("updates", request)
        #expect(current["updates"]?.list.first?["status"] == .string("current"))
        #expect(try await f.perform("updates", cached)["updates"] == current["updates"])
        let checkedAt = try #require(current["updates"]?.list.first?["checkedAt"]?.text)
        #expect(ISO8601DateFormatter().date(from:checkedAt) != nil)
        try await f.remote.publish("1.0.1")
        let fresh = try await f.perform("updates", request)
        let notice = try #require(fresh["updates"]?.list.first)
        #expect(notice["status"] == .string("available"))
        #expect(notice["installation"] == .string(item.storageKey) && notice["version"] == .string("1.0.1"))
        #expect(notice["digest"]?.text.count == 64 && notice["name"] == .string(item.manifest.name))
        #expect(try await f.check().isEmpty)
        #expect(try await f.perform("updates", cached)["updates"]?.list.first == notice)
        #expect(await f.remote.requests.count == prior + 2)
        await #expect(throws:(any Error).self) {
            try await f.perform("updates", ["workspaceID":.id(UUID()), "fresh":.bool(true)])
        }
        try await f.perform("policy", ["installation":.string(item.storageKey), "updatePolicy":.string("notify")])
        #expect(try await f.perform("updates", cached)["updates"]?.list.isEmpty == true)
        let notified = try #require(try await f.check().first)
        #expect(notified["status"] == .string("available") && notified["digest"] == notice["digest"])
        let count = await f.remote.requests.count
        #expect(try await f.perform("updates", cached)["updates"]?.list.first == notified)
        #expect(await f.remote.requests.count == count)
        let final = try #require(await f.service.store.snapshot().installed?[item.storageKey])
        #expect(final.updatePolicy == "notify" && final.generation == item.generation)
    }

    @Test func noPairedDeviceRequiredForHostStartupOrPeriodicChecks() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let item = try await f.install("Aides-Project/comp-writing")
        try await f.join(item)
        try await f.migrateLegacyPause(in: f.area.id)
        try await f.service.store.update { state in
            state.installed?[item.storageKey]?.updatePolicy = nil // Before the explicit policy setting
            state.app.devices = []
            state.tokenOwners = [:]
        }
        try await f.remote.publish("1.0.1")
        let priorRequests = await f.remote.requests.count
        let scheduler = Task { await f.service.monitorComponentUpdates(distribution:f.distribution) }
        defer { scheduler.cancel() }
        for _ in 0..<200 {
            if await f.service.store.snapshot().installed?[item.storageKey]?.manifest.version == "1.0.1" { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        scheduler.cancel()
        await scheduler.value
        let result = await f.service.store.snapshot()
        #expect(await f.remote.requests.count == priorRequests + 3)
        #expect(result.installed?[item.storageKey]?.manifest.version == "1.0.1")
        #expect(result.componentsEnabled(f.area.id) && result.app.devices.isEmpty)
        #expect(result.componentMembership[f.area.id] == [item.storageKey])
        #expect(result.components.activationChoices?.map(\.enabled) == [false])
        #expect(result.bindings?.isEmpty != false)
        #expect(try f.gateway.policy.componentMaintenance(in:result).device == nil)
        let prior = await f.remote.requests.count
        let now = ContinuousClock.now
        _ = try await f.service.componentUpdates.scan(.periodic, service:f.service, gateway:f.gateway,
                                                       distribution:f.distribution, now:now)
        #expect(await f.remote.requests.count == prior)
        try await f.remote.publish("1.0.2")
        let review = try await f.service.componentUpdates.scan(.periodic, service:f.service, gateway:f.gateway,
            distribution:f.distribution, now:now.advanced(by:.seconds(21_601)))
        #expect(review.first?["status"] == .string("review"))
        #expect(await f.service.store.snapshot().installed?[item.storageKey]?.manifest.version == "1.0.1")
    }

    @Test func aBackgroundScanCannotPopulateOrOverwriteManualHistory() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let writing = try await f.install("Aides-Project/comp-writing")
        try await f.perform("policy", ["installation":.string(writing.storageKey), "updatePolicy":.string("manual")])
        let bytes = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path:"Fixtures/ComponentContract/observations.zip"))
        let other = try await f.seedLegacy(bytes)
        try await f.service.store.update { state in
            state.installed?[other.storageKey]?.github = ComponentOrigin(repository:"Aides-Project/comp-observations",
                ownerID:OfficialCatalog.ownerID, repositoryID:456, version:other.manifest.version,
                digest:LocalImport.digest(bytes))
        }
        func manualResult() async throws -> CJ? {
            try await f.perform("updates", ["cachedOnly":.bool(true)])["updates"]?.list.first {
                $0["installation"] == .string(writing.storageKey)
            }
        }
        _ = try await f.check()
        #expect(try await manualResult() == nil)
        _ = try await f.perform("updates", ["fresh":.bool(true)])
        let explicit = try #require(try await manualResult())
        #expect(explicit["status"] == .string("current"))
        try await f.remote.publish("1.0.1")
        _ = try await f.service.componentUpdates.scan(.online, service:f.service, gateway:f.gateway,
                                                     distribution:f.distribution)
        #expect(try await manualResult() == explicit)
        _ = try await f.perform("updates", ["fresh":.bool(true)])
        #expect(try await manualResult()?["status"] == .string("available"))
        let package = try #require(await f.service.store.snapshot().installed?[writing.storageKey])
        #expect(package.generation == writing.generation && package.updatePolicy == "manual")
    }

    @Test func checksCoalesceAndPolicyIsVerifiedAgainAtCommit() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let item = try await f.install("Aides-Project/comp-writing")
        let other = PairedDevice(name:"Second")
        try await f.service.store.update { $0.app.devices.append(other) }
        try await f.remote.publish("1.0.1")
        let before = await f.remote.requests.count
        await f.remote.interrupt { try await Task.sleep(for:.milliseconds(120)) }
        let input = CJ.object(["action":.string("updates"), "fresh":.bool(true)])
        async let first = f.gateway.manage(input,device:f.device.id,service:f.service,distribution:f.distribution)
        async let second = f.gateway.manage(input,device:other.id,service:f.service,distribution:f.distribution)
        let values = try await [first,second]
        #expect(values[0] == values[1] && values[0]["updates"]?.list.first?["status"] == .string("installed"))
        let requests = await f.remote.requests.dropFirst(before)
        #expect(requests.count == 3 && requests.filter { $0.hasSuffix(".zip") }.count == 1)
        #expect(await f.service.store.snapshot().installed?[item.storageKey]?.effectiveUpdatePolicy == "auto")

        try await f.remote.publish("1.0.2")
        await f.remote.interrupt {
            try await f.perform("policy", ["installation":.string(item.storageKey), "updatePolicy":.string("manual")])
        }
        let changed = try await f.perform("updates", ["fresh":.bool(true)])
        #expect(changed["updates"]?.list.first?["status"] == .string("unavailable"))
        let final = try #require(await f.service.store.snapshot().installed?[item.storageKey])
        #expect(final.updatePolicy == "manual" && final.manifest.version == "1.0.1")
    }

    @Test func aConcurrentApprovedReplacementInvalidatesTheOldScanWithoutHidingIt() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let original = try await f.install("Aides-Project/comp-writing")
        try await f.remote.publish("1.0.1")
        let approved = try await f.selection()
        await f.remote.interrupt { try await f.perform("install", approved) }
        let result = try await f.perform("updates", ["fresh":.bool(true)])
        #expect(result["updates"]?.list.count == 1)
        #expect(result["updates"]?.list.first?["status"] == .string("unavailable"))
        let replacement = try #require(await f.service.store.snapshot().installed?[original.storageKey])
        #expect(replacement.generation != original.generation && replacement.manifest.version == "1.0.1")
        let refreshed = try await f.perform("updates", ["fresh":.bool(true)])
        #expect(refreshed["updates"]?.list.first?["status"] == .string("current"))
    }

    @Test func oneUnavailablePackageDoesNotBlockAnotherReplacement() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let writing = try await f.install("Aides-Project/comp-writing")
        let bytes = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path:"Fixtures/ComponentContract/observations.zip"))
        let observations = try await f.seedLegacy(bytes)
        try await f.service.store.update { state in
            state.installed?[observations.storageKey]?.github = ComponentOrigin(repository:"Aides-Project/comp-observations",
                ownerID:OfficialCatalog.ownerID, repositoryID:456, version:observations.manifest.version,
                digest:LocalImport.digest(bytes))
            state.installed?[observations.storageKey]?.digest = LocalImport.digest(bytes)
        }
        // The signed index advertises two updates. The test transport has no Observations archive.
        try await f.remote.publish("1.0.1", additional:[.object([
            "id":.string("observations"), "name":.string("Observations"), "version":.string("1.0.2"),
            "repository":.string("Aides-Project/comp-observations"), "repositoryID":.int(456),
            "ownerID":.int(OfficialCatalog.ownerID), "minAidesVersion":.string("0.5.0"),
            "category":.string("sample"), "description":.string("Synthetic missing archive"),
            "size":.int(bytes.count), "filename":.string("observations-1.0.2.zip"),
            "digest":.string(LocalImport.digest(bytes)), "commit":.string(String(repeating:"b", count:64)),
            "entries":.array([.object(["kind":.string("view"), "id":.string("history")])]), "capabilities":.array([])
        ])])
        let rows = try #require(try await f.perform("updates", ["fresh":.bool(true)])["updates"]?.list)
        #expect(rows.count == 2)
        #expect(rows.first { $0["installation"]?.text == observations.storageKey }?["status"] == .string("unavailable"))
        #expect(rows.first { $0["installation"]?.text == writing.storageKey }?["status"] == .string("installed"))
        let after = await f.service.store.snapshot()
        #expect(after.installed?[observations.storageKey]?.generation == observations.generation)
        #expect(after.installed?[writing.storageKey]?.manifest.version == "1.0.1")
        try f.gateway.registry.verifyContents(observations)
    }

    @Test func failedFetchBacksOffAndOnlyARecoveryTriggersAnOnlineCheck() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let item = try await f.install("Aides-Project/comp-writing")
        await f.remote.disconnect()
        let monitor = ComponentConnectivity()
        #expect(!monitor.recovered(.satisfied))
        #expect(!monitor.recovered(.satisfied))
        #expect(!monitor.recovered(.unsatisfied))
        #expect(monitor.recovered(.satisfied))
        let before = await f.remote.requests.count
        let start = ContinuousClock.now
        func check(_ elapsed: Int) async throws -> String? {
            try await f.service.componentUpdates.scan(.periodic, service:f.service, gateway:f.gateway,
                distribution:f.distribution, now:start.advanced(by:.seconds(elapsed))).first?["status"]?.text
        }
        #expect(try await check(0) == "unavailable")
        #expect(try await check(600) == "unavailable")
        #expect(await f.remote.requests.count == before + 1)
        #expect(try await check(901) == "unavailable")
        #expect(try await check(1802) == "unavailable")
        #expect(await f.remote.requests.count == before + 2)
        try await f.remote.publish("1.0.1")
        let resumed = try await f.service.componentUpdates.scan(.online, service:f.service, gateway:f.gateway,
            distribution:f.distribution, now:start.advanced(by:.seconds(1803)))
        #expect(resumed.first?["status"] == .string("installed"))
        #expect(await f.service.store.snapshot().installed?[item.storageKey]?.manifest.version == "1.0.1")
    }

    @Test func signatureCompatibilityWithdrawalAndInterruptedUpdatePreservePriorBytes() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let initial = try await f.install("Aides-Project/comp-writing")
        let fresh = CJ.object(["action":.string("updates"), "fresh":.bool(true)])
        func status() async throws -> String? {
            try await f.gateway.manage(fresh, device:f.device.id, service:f.service,
                                       distribution:f.distribution)["updates"]?.list.first?["status"]?.text
        }
        let stranger = MockReleaseSource()
        try await stranger.publish("1.0.1")
        let badSignature = ComponentDistribution(keys:f.distribution.keys, fetch:{ try await stranger.fetch($0) })
        let rejected = try await f.gateway.manage(fresh, device:f.device.id, service:f.service, distribution:badSignature)
        #expect(rejected["updates"]?.list.first?["status"] == .string("unavailable"))
        #expect(await stranger.requests == [OfficialCatalog.url])
        try await f.remote.publish("1.0.1", changes:["minAidesVersion":.string("99.0.0")])
        #expect(try await status() == "incompatible")
        try await f.remote.publish("1.0.1", withdrawn:true)
        #expect(try await status() == "withdrawn")
        try await f.remote.publish("1.0.1", changes:["repositoryID":.int(456)])
        #expect(try await status() == "blocked")
        try await f.remote.publish("1.0.1")
        await f.remote.truncateDownload()
        #expect(try await status() == "unavailable")
        let reopened = try await AidesService(host:f.service.host)
        let item = try #require(await reopened.store.snapshot().installed?[initial.storageKey])
        #expect(item.generation == initial.generation && item.digest == initial.digest)
        try f.gateway.registry.verifyContents(item)
        await f.remote.truncateDownload(false)
        _ = try await reopened.componentUpdates.scan(.periodic, service:reopened,
            gateway:f.gateway, distribution:f.distribution)
        let updated = try #require(await reopened.store.snapshot().installed?[initial.storageKey])
        #expect(updated.manifest.version == "1.0.1" && updated.generation != initial.generation)
        try f.gateway.registry.verifyContents(updated)
    }
}
