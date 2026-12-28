import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    // Nonpositive second steps read the directory or schema, not another page.
    @Test(arguments: [(1, 2, 4), (2, 1, 4), (1, 3, 4), (1, 1, 4),
                      (1, 0, 4), (1, -1, 4), (1, 3, 2), (1, 2, 2)])
    func repeatedFirstPage(_ first: Int, _ second: Int, _ total: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(2, enabled: 2, perPackage: 1, on: f, paged: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let id = try await store.update { state in
            let package = try #require(state.installed?.values.first { $0.manifest.id == "synthetic0" })
            let binding = try #require(state.bindings?.first { $0.component == package.storageKey })
            let dataset = try #require(state.components.settings[binding.id]?["dataset"]?.uuid)
            state.components.datasets[dataset]?.records["rows"] = (1...total).map {
                .object(["id": .string("entry-K\($0)")])
            }
            state.revise()
            return binding.id
        }
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let before = await live()
        var selection = TurnSelection(revision: before.contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.approved = [id]
        selection.lookup = true
        let claim = try await chat.submit("Inspect only the first three rows of Catalog 0.",
                                          peer: true, selection: selection)
        let state = await live()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store)
        var loop = AgentLoop()
        func command(_ handle: String, _ limit: Int) -> String {
            if limit < 0 { return #"{"requests":[{"op":"search_operations","query":"*"}]}"# }
            if limit == 0 { return #"{"requests":[{"op":"describe_operation","handle":"\#(handle)"}]}"# }
            return #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":\#(limit)}}]}"#
        }
        _ = try turn.plan(.lookup, model: f.model)
        let handle = try #require(turn.offers.first { $0.op == "read_operation" }?.handle)
        let start = try await turn.evaluate(command(handle, first), latest: live)
        _ = loop.observe(start)
        #expect(start.verified == 1 && start.missing == 1 && !loop.finished)
        _ = try turn.plan(.lookup, model: f.model)
        let other = try #require(turn.catalog.operations.first { $0.binding.id != id })
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(command(other.handle, 3), latest: live) }
        #expect(turn.missingCount == 1)
        let end = try await turn.evaluate(command(handle, second), latest: live)
        _ = loop.observe(end)
        let covered = min(total, max(first, second))
        let full = covered == min(total, 3)
        let distinct = second <= 0 || second == first ? 1 : 2
        #expect(end.duplicateOnly == (first == second))
        #expect(end.missing == (full ? 0 : 1))
        #expect(loop.finished == (full || end.duplicateOnly))
        #expect(turn.completedPageCount == (full ? covered : nil))
        if !full {
            #expect(turn.readConstraint?.contains("Only \(covered) of the requested first 3 rows") == true)
        }
        let receipts = (await live()).agentReceipts(claim.run.id)
        #expect(receipts.count == distinct && receipts.allSatisfy { $0.1["binding"]?.uuid == id })
        #expect(Set(receipts.compactMap { $0.1["actionKey"]?.text }).count == distinct)
        let proof = try turn.evidence()
        var resumed = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, recovering: true, componentStore: store)
        var invalidated = resumed
        try await resumed.restore(proof, latest: live)
        #expect(resumed.completedPageCount == turn.completedPageCount)
        #expect(resumed.missingCount == end.missing && resumed.readConstraint == turn.readConstraint)
        #expect((await live()).agentReceipts(claim.run.id).count == distinct)
        var reply = try resumed.plan(.reply, model: f.model)
        #expect(reply.coverage.verified == distinct && reply.coverage.missing == end.missing)
        while try reply.trimOptional() {}
        #expect(reply.coverage.missing == end.missing + distinct - reply.coverage.verified)
        if full {
            #expect(try reply.input.reviewableText().contains("entry-K\(covered)"))
        } else {
            #expect(reply.coverage.missing > 0)
            #expect(try !reply.input.reviewableText().contains("entry-K3"))
        }
        var stale = await live()
        let dataset = try #require(stale.components.settings[id]?["dataset"]?.uuid)
        stale.components.datasets[dataset]?.revision += 1
        await #expect(throws: (any Error).self) { try await invalidated.restore(proof, latest: fixedState(stale)) }
    }

    @Test(arguments: [
        ("Delta", "Delta", true),
        ("Delta", "Delta North", false),
        ("Delta", "Delta 10", false),
        ("Delta inventory", "Delta inventory", true),
        ("Delta inventory", "Delta", true),
        ("Delta inventory", "Delta inventory archive", false)
    ])
    func inheritedPageTitle(_ name: String, _ requested: String, _ allowed: Bool) async throws {
        let prior = "Only read two rows from \(name)."
        let ask = "Inspect \(requested) using the agreed limit."
        #expect(ReadConditions.pageDecision(prior, for: name, request: ask) == allowed)
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(1, enabled: 1, perPackage: 1, on: f, guidance: "Normally read five rows.", paged: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let id = try await store.update { state in
            let id = try #require(state.bindings?.first { $0.kind == .connector }?.id)
            var settings = try #require(state.components.settings[id]?.objectValue)
            settings["name"] = .string(name)
            state.components.settings[id] = .object(settings)
            state.revise()
            return id
        }
        try await chat.reply(prior, answer: "OK.")
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let before = await live()
        var selection = TurnSelection(revision: before.contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.approved = [id]
        selection.skill = try #require(before.bindings?.first { $0.kind == .skill }?.id)
        selection.lookup = true
        let claim = try await chat.submit(ask, peer: true, selection: selection)
        let state = await live()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store)
        _ = try turn.plan(.lookup, model: f.model)
        if let h = turn.offers.first(where: { $0.op == "read_resource" })?.handle {
            _ = try await turn.evaluate(#"{"requests":[{"op":"read_resource","handle":"\#(h)"}]}"#, latest: live)
        }
        let menu = try turn.plan(.lookup, model: f.model).input.reviewableText()
        let operation = try #require(turn.catalog.operations.first)
        #expect(menu.contains("Earlier user limit verified") == allowed)
        #expect(turn.offers.contains { $0.handle == operation.handle } == allowed)
        func read(_ limit: Int) -> String {
            #"{"requests":[{"op":"read_operation","handle":"\#(operation.handle)","input":{"limit":\#(limit)}}]}"#
        }
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(read(3), latest: live) }
        if allowed {
            _ = try await turn.evaluate(read(2), latest: live)
        } else {
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(read(2), latest: live) }
        }
        #expect((await live()).agentReceipts(claim.run.id).count == (allowed ? 1 : 0))
    }
}
