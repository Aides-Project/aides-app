import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct PlanningGuidanceTests {
    // Two independent installations in one area. The first exposes a method
    // and a table. Only the second table contains the requested record.
    private func prepare(_ f: OperationFixture, first: String, second: String,
                         selected: Bool) async throws -> (TurnSession, ClaimedReply) {
        try await AgentScaleTests().install(1, enabled: 1, perPackage: 1, on: f,
                                           guidance: first, paged: true, supplement: "Appendix", titled: true)
        try await f.service.store.update { state in
            state.app.chats[0].messages.append(Message("Imported bluebells HJ48.", role: .user))
            state.revise()
        }
        return try await BindingAuditTests().prepare(f, "Check the sample.", picked: selected,
                                                     titles: true, guideRule: second)
    }

    private func menu(_ turn: inout TurnSession, _ model: ModelProfile) throws -> String {
        let calls = turn.calls
        guard case let .request(plan) = try turn.prepareLookup(model: model) else {
            throw StorageError("Unrelated lookups must remain available.")
        }
        #expect(turn.calls == calls + 1)
        #expect(ContextBudget(model: model, purpose: .lookup).accommodates(plan.input))
        return plan.input.blocks.map(\.text).joined(separator: "\n")
    }

    @Test(arguments: [16_384, 32_768])
    func twoCompleteMethodsAndEarlierHistory(_ window: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let first = String(repeating: "alpha ", count: 683) + "first-end"
        let second = String(repeating: "说明", count: 683) + "second-end"
        let (seed, claim) = try await prepare(f, first: first, second: second, selected: true)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var model = f.model
        model.contextLength = window
        var turn = seed
        let initial = try menu(&turn, model)
        #expect(initial.contains(second) && !initial.contains(first))
        let load = try #require(turn.offers.first { $0.op == "load_skill" })
        _ = try await turn.evaluate(BindingAuditTests().proposal("load_skill", load.handle), latest: live)
        let text = try menu(&turn, model)
        #expect(text.contains(first) && text.contains(second) && text.contains("search_history"))
        #expect(!text.contains("HJ48"))
        #expect(turn.offers.filter { $0.op == "read_operation" }.count == 2)
        _ = try await turn.evaluate(#"{"requests":[{"op":"search_history","query":"bluebells"}]}"#, latest: live)
        #expect(turn.items.contains { $0.kind == .history && $0.text.contains("HJ48") })
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        var restored = seed
        try await restored.restore(turn.evidence(), latest: live)
        let replay = try menu(&restored, model)
        #expect(replay.contains(first) && replay.contains(second))
    }

    @Test func reloadingDeferredMethodSwitchesOnlyItsOwnTable() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let a = String(repeating: "window ", count: 1_100) + "first-end"
        let b = String(repeating: "pages ", count: 1_280) + "second-end"
        let (seed, claim) = try await prepare(f, first: a, second: b, selected: false)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        var model = f.model
        model.contextLength = 8_192
        _ = try menu(&turn, model)
        let first = try #require(turn.offers.first { $0.op == "load_skill" && $0.name.contains("Reading guide") })
        let second = try #require(turn.offers.first { $0.op == "load_skill" && $0.name.contains("Batch guide") })
        for (index, handle) in [first.handle, second.handle, first.handle].enumerated() {
            try #require(turn.offers.contains { $0.handle == handle })
            _ = try await turn.evaluate(BindingAuditTests().proposal("load_skill", handle), latest: live)
            let body = try menu(&turn, model)
            #expect(body.contains(a) == (index != 1))
            #expect(body.contains(b) == (index == 1))
            if index == 0 { continue }
            let reads = turn.offers.filter { $0.op == "read_operation" }
            #expect(reads.count == 1)
            #expect(reads.first?.name.contains(index == 1 ? "Shelf loans" : "Item 0000") == true)
        }
        #expect(turn.reads == 2)
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test func omittedMethodBlocksItsTableOnly() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let large = "guide-start " + String(repeating: "材料", count: 4_000) + " guide-end"
        let (seed, claim) = try await prepare(f, first: large, second: "Shelf method", selected: false)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        var model = f.model
        model.contextLength = 8_192
        _ = try menu(&turn, model)
        let old = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Item 0000") })
        let guide = try #require(turn.offers.first { $0.op == "load_skill" && $0.name.contains("Reading guide") })
        _ = try await turn.evaluate(BindingAuditTests().proposal("load_skill", guide.handle), latest: live)
        let body = try menu(&turn, model)
        #expect(body.contains("guidance did not fit"))
        #expect(!body.contains("guide-start") && !body.contains("guide-end"))
        #expect(!turn.offers.contains { $0.handle == old.handle })
        let denied = BindingAuditTests().page(old.handle, 1)
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(denied, latest: live) }
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        _ = try await turn.evaluate(#"{"requests":[{"op":"search_history","query":"bluebells"}]}"#, latest: live)
        #expect(turn.items.contains { $0.kind == .history && $0.text.contains("HJ48") })
        _ = try menu(&turn, model)
        let other = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Shelf loans") })
        _ = try await turn.evaluate(BindingAuditTests().page(other.handle, 2), latest: live)
        #expect(turn.items.contains { $0.kind == .reference && $0.text.contains("Wild Fern") })
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
        var restored = seed
        try await restored.restore(turn.evidence(), latest: live)
        model.contextLength = 32_768
        let restoredBody = try menu(&restored, model)
        #expect(restoredBody.contains(large))
        #expect(restored.offers.contains { $0.handle == old.handle })
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
    }

    @Test(arguments: [true, false])
    func sameFrameCanLoadAnUnrelatedGuideOnly(_ first: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, first: "Independent method", second: "Shelf method", selected: false)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try menu(&turn, f.model)
        let read = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Shelf loans") })
        let query = #"{"op":"read_operation","handle":"\#(read.handle)","input":{"limit":2}}"#
        func batch(_ handle: String) -> String {
            let load = #"{"op":"load_skill","handle":"\#(handle)"}"#
            let entries = (first ? [load,query] : [query,load]).joined(separator: ",")
            return #"{"requests":[\#(entries)]}"#
        }
        let same = try #require(turn.offers.first { $0.op == "load_skill" && $0.name.contains("Batch guide") })
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(batch(same.handle), latest: live) }
        #expect(turn.reads == 0 && !turn.items.contains { $0.kind == .skill })
        let other = try #require(turn.offers.first { $0.op == "load_skill" && $0.name.contains("Reading guide") })
        _ = try await turn.evaluate(batch(other.handle), latest: live)
        #expect(turn.items.contains { $0.kind == .skill && $0.text.contains("Independent method") })
        #expect(turn.items.contains { $0.kind == .reference && $0.text.contains("Wild Fern") })
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
    }
}
