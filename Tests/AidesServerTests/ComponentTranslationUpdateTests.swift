import AidesCore
import Foundation
import Testing
@testable import AidesServer

private extension MockReleaseSource {
    func localized(_ version: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        overrides[version] = try Data(contentsOf: root.appending(path: "Fixtures/ComponentUpdates/localized-" + version + ".zip"))
        try publish(version, changes: ["description":.string(""), "minAidesVersion":.string("0.7.0"),
            "entries":.array([.object(["kind":.string("view"), "id":.string("example")])])])
    }
}

struct ComponentTranslationUpdateTests {
    @Test(arguments: ["manual", "notify"])
    func confirmedTranslationUpdateAndSameVersionReinstallKeepOnlyExistingGrants(_ policy: String) async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        try await f.remote.localized("1.0.0")
        let receipt = try await f.perform("install", f.selection())
        let key = try #require(receipt["installation"]?.text)
        let original = try #require(await f.service.store.snapshot().installed?[key])
        try await f.join(original)
        try await f.perform("policy", ["installation": .string(key), "updatePolicy": .string(policy)])
        try await f.service.store.update { state in
            for enabled in [true, false] {
                var binding = ComponentBinding(area: f.area.id, component: key, kind: .view, entry: "example")
                binding.enabled = enabled
                try state.bind(binding)
                try state.recordBindingChoice(binding.id)
            }
        }
        let before = await f.service.store.snapshot()
        try await f.remote.localized("1.0.1")
        try await f.perform("install", f.selection())
        let updated = await f.service.store.snapshot()
        let current = try #require(updated.installed?[key])
        #expect(current.generation != original.generation)
        #expect(current.executionGeneration == original.generation)
        #expect(current.effectiveUpdatePolicy == policy)
        #expect(try TaskBasis.fingerprint(before.bindings) == TaskBasis.fingerprint(updated.bindings))
        try await f.perform("install", f.selection())
        let same = await f.service.store.snapshot()
        #expect(same.installed?[key]?.generation == current.generation)
        #expect(try TaskBasis.fingerprint(before.bindings) == TaskBasis.fingerprint(same.bindings))
        #expect(same.components.activationChoices?.map(\.enabled) == [true, false])

        try await f.remote.localized("1.0.2")
        try await f.perform("install", f.selection())
        let changed = await f.service.store.snapshot()
        #expect(changed.bindings?.count == 2)
        #expect(changed.bindings?.allSatisfy { !$0.enabled } == true)
        #expect(changed.installed?[key]?.executionGeneration == nil)
        #expect(changed.components.activationChoices?.map(\.enabled) == [true, false])
    }

    @Test func rejectedDowngradeKeepsChoicesAndUninstallDoesNotTransferThem() async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        try await f.remote.localized("1.0.1")
        let receipt = try await f.perform("install", f.selection())
        let key = try #require(receipt["installation"]?.text)
        let original = try #require(await f.service.store.snapshot().installed?[key])
        try await f.join(original)
        try await f.service.store.update { state in
            let binding = ComponentBinding(area: f.area.id, component: key, kind: .view, entry: "example")
            try state.bind(binding)
            try state.recordBindingChoice(binding.id)
        }
        let before = await f.service.store.snapshot()
        try await f.remote.localized("1.0.0")
        let rollback = try await f.selection()
        await #expect(throws: (any Error).self) { try await f.perform("install", rollback) }
        let unchanged = await f.service.store.snapshot()
        #expect(unchanged.installed?[key]?.generation == original.generation)
        #expect(unchanged.contextRevision == before.contextRevision)
        #expect(try TaskBasis.fingerprint(before.bindings) == TaskBasis.fingerprint(unchanged.bindings))
        #expect(unchanged.components.activationChoices?.map(\.enabled) == [true])

        try await f.remote.localized("1.0.1")
        try await f.perform("uninstall", ["installation": .string(key)])
        let fresh = try await f.perform("install", f.selection())
        let after = await f.service.store.snapshot()
        #expect(fresh["installation"]?.uuid != original.installation)
        #expect(after.componentMembership.isEmpty && after.bindings?.isEmpty == true)
        #expect(after.components.activationChoices?.isEmpty != false)
    }

    @Test func verifiedTranslationOnlyUpgradePreservesGrantsAndOffSwitches() async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        try await f.remote.localized("1.0.0")
        let receipt = try await f.perform("install", f.selection())
        let key = try #require(receipt["installation"]?.text)
        let original = try #require(await f.service.store.snapshot().installed?[key])
        #expect(original.effectiveUpdatePolicy == "auto")
        try await f.join(original)
        let paused = Area(name: "Paused", icon: .book, sortOrder: 1)
        try await f.service.store.update { state in
            state.app.areas.append(paused)
            state.components.areaMembers?[paused.id] = [key]
            for area in [f.area, paused] {
                var binding = ComponentBinding(area: area.id, component: key, kind: .view, entry: "example")
                binding.enabled = area.id != paused.id
                try state.bind(binding)
            }
            state.installed?[key]?.updatePolicy = nil // previously installed without a user override
        }
        try await f.migrateLegacyPause(in: paused.id)
        let before = await f.service.store.snapshot()
        let firstCatalog = try await f.perform("catalog", ["localeCapability":.int(3)])
        try await f.remote.localized("1.0.1")
        let results = try await f.perform("updates", ["fresh":.bool(true)])
        #expect(results["updates"]?.list.first?["status"] == .string("installed"))
        let after = await f.service.store.snapshot()
        let updated = try #require(after.installed?[key])
        try f.gateway.registry.verifyContents(updated)
        #expect(updated.generation != original.generation)
        #expect(results["updates"]?.list.first?["generation"]?.uuid == updated.generation)
        let cached = try await f.perform("updates", ["cachedOnly": .bool(true)])
        #expect(cached["updates"]?.list.first?["generation"]?.uuid == updated.generation)
        #expect(updated.executionGeneration == original.generation)
        #expect(updated.manifest.version == "1.0.1")
        #expect(updated.definitions?["locales/en.json"]?["draft.title"] == .string("Manuscript"))
        let catalog = try await f.perform("catalog", ["localeCapability":.int(3)])
        let row = try #require(catalog["installations"]?.list.first)
        #expect(row["localeStamp"] != firstCatalog["installations"]?.list.first?["localeStamp"])
        #expect(row["locales"]?["zh-Hans"]?["draft.title"] == .string("手稿"))
        #expect(after.componentMembership == before.componentMembership)
        #expect(after.components.pausedAreas == nil && after.componentsEnabled(paused.id))
        #expect(after.bindings?.first { $0.area == paused.id }?.enabled == false)
        #expect(after.bindings?.first { $0.area == f.area.id }?.enabled == true)
        #expect(after.components.pauseMigrationNotices == before.components.pauseMigrationNotices)
        #expect(try TaskBasis.fingerprint(after.bindings) == TaskBasis.fingerprint(before.bindings))
        try await f.remote.localized("1.0.2")
        let review = try await f.perform("updates", ["fresh":.bool(true)])
        #expect(review["updates"]?.list.first?["status"] == .string("review"))
        let final = await f.service.store.snapshot()
        #expect(final.installed?[key]?.generation == updated.generation)
        try f.gateway.registry.verifyContents(updated)
    }
}
