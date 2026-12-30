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
