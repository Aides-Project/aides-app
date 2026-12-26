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
            state.components.pausedAreas = [paused.id]
            state.installed?[key]?.updatePolicy = nil // previously installed without a user override
        }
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
        #expect(after.components.pausedAreas == [paused.id])
        #expect(try TaskBasis.fingerprint(after.bindings) == TaskBasis.fingerprint(before.bindings))
        try await f.remote.localized("1.0.2")
        let review = try await f.perform("updates", ["fresh":.bool(true)])
        #expect(review["updates"]?.list.first?["status"] == .string("review"))
        let final = await f.service.store.snapshot()
        #expect(final.installed?[key]?.generation == updated.generation)
        try f.gateway.registry.verifyContents(updated)
    }
}
