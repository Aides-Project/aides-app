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
        #expect(turn.offers.contains { $0.op == "load_skill" } == lookup)
        #expect(turn.offers.contains { $0.op == "read_operation" })
        #expect(turn.items.allSatisfy { $0.kind != .skill && $0.kind != .reference })
        _ = try await turn.evaluate(#"{"action":"answer"}"#, latest:{ await store.snapshot() })
        #expect(turn.reads == 0 && turn.verifiedCount == 0)
        #expect((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test(arguments: [false, true])
    func discoveryDoesNotGrantAManualOrRevokedMethod(_ lookup: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, "Load Batch guide and Layout guide.",
                                              manual:true, secondGuide:true, lookup:lookup)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let search = #"{"requests":[{"op":"search_skills","query":"Batch guide"}]}"#
        if lookup {
            let choices = turn.offers.filter { $0.op == "load_skill" }
            try #require(choices.count == 1 && choices[0].name.contains("Layout"))
            _ = try await turn.evaluate(search,latest:live)
            let checked = try turn.evidence().checked(for:turn.request)
            #expect(checked.operations.last?.outcome == .noMatch)
            _ = try turn.prepareLookup(model:f.model)
            #expect(turn.offers.filter { $0.op == "load_skill" }.map(\.handle) == [choices[0].handle])

            // Changed after the menu was rendered. The original offer cannot
            // revive a revoked Skill or switch to the manual one.
            var changed = await live()
            var method = try #require(changed.bindings?.first { $0.kind == .skill && $0.entry == "sample-layout" })
            method.enabled = false
            try changed.bind(method)
            let unavailable = fixedState(changed)
            let load = proposal("load_skill", choices[0].handle)
            await #expect(throws:(any Error).self) { try await turn.evaluate(load,latest:unavailable) }
        } else {
            #expect(turn.offers.allSatisfy { $0.op != "load_skill" })
            await #expect(throws:LookupFailure.self) { try await turn.evaluate(search,latest:live) }
            let forged = proposal("load_skill","s1")
            await #expect(throws:LookupFailure.self) { try await turn.evaluate(forged,latest:live) }
        }
        #expect(!turn.items.contains { $0.kind == .skill || $0.text.contains("V-76") || $0.text.contains("Z-84") })
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test(arguments:[false,true])
    func explicitlyChosenManualGuideKeepsItsOwnSupplement(_ selected: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,_) = try await prepare(f,"Check the sample.",manual:true,picked:selected,secondGuide:true,lookup:false)
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        #expect(!turn.offers.contains { $0.op == "load_skill" })
        #expect(turn.items.contains { $0.text.contains("V-76") } == selected)
        #expect(turn.offers.contains { $0.op == "read_resource" && $0.name.contains("details.md") } == selected)
        #expect(!turn.items.contains { $0.text.contains("Z-84") })
        if !selected {
            let store = f.service.store
            await #expect(throws:LookupFailure.self) {
                try await turn.evaluate(#"{"requests":[{"op":"search_skills","query":"Batch"}]}"#,
                                        latest:{ await store.snapshot() })
            }
        }
    }
}
