import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension BindingAuditTests {
    @Test(arguments: [false,true], ["Use the Batch guide to inspect Cedar desk.", "你好", "不要查表。"])
    func pickerAndDiscoveryAreIndependent(_ lookup: Bool, _ wording: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f,wording,lookup:lookup)
        var turn = seed
        let store = f.service.store
        try #require(turn.needsLookup)
        _ = try turn.prepareLookup(model:f.model)
        #expect(turn.request.basis?.defaultTools == true)
        #expect(turn.offers.contains { $0.op == "load_skill" })
        #expect(turn.offers.contains { $0.op == "read_operation" })
        #expect(turn.items.allSatisfy { $0.kind != .skill && $0.kind != .reference })
        _ = try await turn.evaluate(#"{"action":"answer"}"#, latest:{ await store.snapshot() })
        #expect(turn.reads == 0 && turn.verifiedCount == 0)
        #expect((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test(arguments: [false, true])
    func discoveringManualGuideRequiresItsLiveHandleToRead(_ lookup: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, "Review this sample.",
                                              manual:true, secondGuide:true, lookup:lookup)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let choices = turn.offers.filter { $0.op == "load_skill" }
        let manual = try #require(turn.catalog.skills.first { $0.binding.manual })
        try #require(choices.count == 2 && choices.contains { $0.handle == manual.handle })
        let search = #"{"requests":[{"op":"search_skills","query":"Batch guide"}]}"#
        _ = try await turn.evaluate(search,latest:live)
        let checked = try turn.evidence().checked(for:turn.request)
        #expect(checked.operations.last?.outcome == .directoryOnly)
        _ = try turn.prepareLookup(model:f.model)
        #expect(Set(turn.offers.filter { $0.op == "load_skill" }.map(\.handle)) == Set(choices.map(\.handle)))
        #expect(!turn.items.contains { $0.kind == .skill || $0.text.contains("V-76") || $0.text.contains("Z-84") })

        // A grant revoked after display invalidates the corresponding handle.
        // Neither a guessed handle nor a stale offer may select its sibling.
        var guessed = turn
        let forged = proposal("load_skill", manual.handle + "9")
        await #expect(throws: LookupFailure.self) { try await guessed.evaluate(forged, latest: live) }
        for choice in turn.catalog.skills {
            var changed = await live()
            var method = choice.binding
            method.enabled = false
            try changed.bind(method)
            let unavailable = fixedState(changed)
            var stale = turn
            let load = proposal("load_skill",choice.handle)
            await #expect(throws:(any Error).self) { try await stale.evaluate(load,latest:unavailable) }
            #expect(!stale.items.contains { $0.kind == .skill })
        }
        _ = try await turn.evaluate(proposal("load_skill",manual.handle),latest:live)
        let loaded = turn.items.filter { $0.kind == .skill }
        #expect(loaded.map(\.source.id) == [manual.binding.id])
        #expect(loaded.first?.text.contains("V-76") == true)
        #expect(!turn.items.contains { $0.text.contains("Z-84") || $0.text.contains("K-51") })
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test(arguments:[false,true])
    func explicitlyChosenManualGuideKeepsItsOwnSupplement(_ selected: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,_) = try await prepare(f,"Check the sample.",manual:true,picked:selected,secondGuide:true,lookup:false)
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let available = turn.catalog.skills.filter { !selected || !$0.binding.manual }
        #expect(Set(turn.offers.filter { $0.op == "load_skill" }.map(\.handle)) == Set(available.map(\.handle)))
        #expect(turn.items.contains { $0.text.contains("V-76") } == selected)
        #expect(turn.offers.contains { $0.op == "read_resource" && $0.name.contains("details.md") } == selected)
        #expect(!turn.items.contains { $0.text.contains("Z-84") })
        #expect(!turn.items.contains { $0.text.contains("K-51") })
    }
}
