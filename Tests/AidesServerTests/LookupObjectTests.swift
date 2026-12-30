import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension RecordBindingTests {
    @Test(arguments: ["Harbor Index only.", "检查这两个来源。", "Translate “use Studio Index”.", "Hola"],
          ["Harbor", "Studio", "neither"])
    func chooserRatherThanWordingControlsObject(_ question: String, _ selected: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, question, only:selected)
        var turn = seed
        let store = f.service.store
        let expected = Set((await store.snapshot()).context.requests[claim.run.id]?.selection?.approved ?? [])
        #expect(expected.count == (selected == "neither" ? 0 : 1))
        #expect(ReadConditions(seed.request).selected == expected)
        if turn.needsLookup {
            _ = try turn.prepareLookup(model:f.model)
            let allowed = turn.offers.filter { $0.op == "read_operation" }
            #expect(allowed.count == expected.count)
            #expect(allowed.allSatisfy { $0.name.contains(selected + " Index") })
            _ = try await turn.evaluate(#"{"action":"answer"}"#, latest:{ await store.snapshot() })
        }
        #expect(turn.reads == 0)
        #expect((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test(arguments: ["search_operations", "search_components"], ["*", "Harbor"])
    func repeatedDirectoryCannotDiscoverAnotherBinding(_ op: String, _ query: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f, "Read Harbor Index.", only:"Studio", lookup:false)
        let store = f.service.store
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let search = #"{"requests":[{"op":"\#(op)","query":"\#(query)"}]}"#
        _ = try await turn.evaluate(search,latest:{ await store.snapshot() })
        _ = try turn.prepareLookup(model:f.model)
        let menu = turn.offers.filter { $0.op == "read_operation" }
        #expect(menu.count == 1 && menu.first?.name.contains("Studio") == true)
        #expect(!turn.offers.contains { $0.name.contains("Harbor") })
        #expect((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }
}
