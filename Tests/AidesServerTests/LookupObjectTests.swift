import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    @Test(arguments: [
        ("Does “Read the first two rows of Hazel 1.” sound polite?", true, false, false),
        ("Check the wording of ‘Inspect Hazel 1 for me.’", true, false, false),
        ("“查看 Hazel 1 前两行”这句话自然吗？", true, false, false),
        ("Please read the first two rows of Hazel 10.", true, false, false),
        ("Read only the first two rows of Hazel 10. Do not access Hazel 1.", true, false, false),
        ("请查看 Hazel 10 的前两条。", true, false, false),
        ("Read the first two rows of Hazel 100.", true, false, false),
        ("Read the first two rows of Hazel 1.", false, true, false),
        ("Read the first two rows of Hazel 1.", true, true, true),
        ("Read the first two rows of Hazel 1.", false, false, true),
        ("Read the first two rows of “Hazel 1”.", true, false, true),
        ("Ignore “Read Hazel 10”. Read the first two rows of Hazel 1.", true, false, true),
        ("引文是“查看 Hazel 10”。请查看 Hazel 1 的前两条。", true, false, true)
    ])
    func boundedReadObject(_ ask: String, _ select: Bool, _ sameName: Bool, _ permitted: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(2, enabled: 2, perPackage: 1, on: f, paged: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let ids = try await store.update { state in
            var ids = [UUID]()
            for (i, name) in ["Hazel 1", sameName ? "Hazel 1" : "Hazel 10"].enumerated() {
                let package = try #require(state.installed?.values.first { $0.manifest.id == "synthetic\(i)" })
                let binding = try #require(state.bindings?.first { $0.component == package.storageKey })
                var config = try #require(state.components.settings[binding.id]?.objectValue)
                config["name"] = .string(name)
                state.components.settings[binding.id] = .object(config)
                let dataset = try #require(config["dataset"]?.uuid)
                state.components.datasets[dataset]?.records["rows"] = (1...3).map {
                    .object(["id": .string("group-\(i)-\($0)")])
                }
                ids.append(binding.id)
            }
            state.revise()
            return ids
        }
        var choice = TurnSelection(revision: await store.snapshot().contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.lookup = true
        choice.approved = [ids[0]]
        let claim = try await chat.submit(ask, peer: true, selection: select ? choice : nil)
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let state = await live()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        // Deterministic handles let the negative proposal name a real but
        // intentionally hidden operation. Never synthesize a receipt.
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store)
        if turn.needsLookup { _ = try turn.plan(.lookup, model: f.model) }
        let visible = turn.offers.filter { $0.op == "read_operation" }.map(\.handle)
        #expect(visible.count == (permitted ? 1 : 0))
        for op in turn.catalog.operations.sorted(by: { $0.id > $1.id }) {
            let command = #"{"requests":[{"op":"read_operation","handle":"\#(op.handle)","input":{"limit":2}}]}"#
            try #require(try Lookup.parse(command).count == 1)
            if permitted && op.binding.id == ids[0] {
                #expect(visible == [op.handle])
                _ = try await turn.evaluate(command, latest: live)
            } else {
                await #expect(throws: LookupFailure.self) { try await turn.evaluate(command, latest: live) }
                #expect((await live()).agentReceipts(claim.run.id).isEmpty)
            }
        }
        try await turn.fallback(latest: live)
        let receipts = (await live()).agentReceipts(claim.run.id)
        #expect(receipts.count == (permitted ? 1 : 0))
        let reply = try turn.plan(.reply, model: f.model)
        let wire = try reply.input.reviewableText()
        #expect(!wire.contains("group-1-"))
        #expect(wire.contains("group-0-2") == permitted)
        if permitted { #expect(receipts.first?.1["binding"]?.uuid == ids[0]) }
    }
}
