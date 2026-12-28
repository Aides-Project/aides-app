import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct BindingAuditTests {
    private func prepare(_ f: OperationFixture, _ question: String, siblings: Bool = false,
                         manual: Bool = false, picked: Bool = false) async throws -> (TurnSession, ClaimedReply) {
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let area = try #require(f.chat.areaID)
        let keys = siblings ? ["loans", "holds"] : ["loans"]
        let (account, method) = try await store.update { state in
            let manifest = """
            {"id":"archive","name":"Cedar desk","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0",
             "connectors":[{"id":"records","name":"Records","entry":"connector/records.json"}],
             "skills":[{"id":"desk-audit","name":"Batch guide","description":"Check the sample.","entry":"skills/desk-audit/SKILL.md"}]}
            """
            let collections = keys.map { #"{"id":"\#($0)","schema":{"type":"object"}}"# }
            let ops = keys.map { key in
                """
                {"id":"\(key)","name":"Shelf \(key)","description":"List shelf \(key)",
                 "input":{"type":"object","properties":{"limit":{"type":"integer"}},"required":["limit"]},
                 "output":{"type":"object"},"availability":["agent"],"effects":["read"],
                 "execution":{"adapter":"storage","collection":"\(key)","action":"list"}}
                """
            }
            let connector = """
            {"datasets":[{"id":"rows","version":1,"collections":[\(collections.joined(separator:","))]}],
             "operations":[\(ops.joined(separator:","))]}
            """
            let guide = "---\nname: desk-audit\ndescription: Check the sample.\n---\nRead details.md first. Guide V-76."
            let files = ["component.json": Data(manifest.utf8), "connector/records.json": Data(connector.utf8),
                         "skills/desk-audit/SKILL.md": Data(guide.utf8),
                         "skills/desk-audit/references/details.md": Data("Reference K-51. Respect the user's limit.".utf8)]
            try chat.registry.install(LocalImport(source: "fixture", files: files), state: &state)
            let pack = try #require(state.installed?.values.first { $0.manifest.id == "archive" })
            state.components.areaMembers?[area, default: []].append(pack.storageKey)
            let binding = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "records")
            let definition = try #require(pack.definition(binding))
            let schema = try #require(definition["datasets"]?.list.first)
            var data = ComponentDataset(area: area, name: "Shelf", definition: schema, manager: pack.installation)
            for key in keys {
                data.records[key] = (1...5).map { .object(["id": .string("record-\(key)-\($0)")]) }
            }
            state.components.datasets[data.id] = data
            try state.bind(binding)
            state.components.settings[binding.id] = .object(["dataset": .id(data.id),
                "operations": .array(keys.map { .string($0) })])
            var guideBinding = ComponentBinding(area: area, component: pack.storageKey, kind: .skill, entry: "desk-audit")
            guideBinding.manual = manual
            try state.bind(guideBinding)
            state.revise()
            return (binding.id, guideBinding.id)
        }
        var choice = TurnSelection(revision: await store.snapshot().contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.lookup = true
        choice.approved = [account]
        if picked { choice.skill = method }
        let claim = try await chat.submit(question, peer: true, selection: choice)
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        return (turn, claim)
    }

    private func page(_ handle: String, _ size: Int) -> String {
        #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":\#(size)}}]}"#
    }

    @Test(arguments: ["the first 2", "2"], ["loans", "holds"])
    func exclusiveOperationWithinAccount(_ count: String, _ key: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, "Read \(count) rows of Cedar desk · Shelf \(key) only.", siblings: true)
        var turn = seed
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let chosen = try #require(turn.catalog.operations.first { $0.id == key })
        let sibling = try #require(turn.catalog.operations.first { $0.id != key })
        try #require(chosen.binding.id == sibling.binding.id && chosen.explicit && sibling.explicit)
        guard case .request(let plan) = try turn.prepareLookup(model: f.model) else {
            Issue.record("The named list is available")
            return
        }
        let handle = try #require(turn.offers.first { $0.handle.hasPrefix(chosen.handle + "-") }?.handle)
        let other = turn.offers.first { $0.handle.hasPrefix(sibling.handle + "-") }
        #expect(other == nil)
        #expect(try !plan.input.reviewableText().contains(sibling.title))
        let wrong = page(other?.handle ?? (sibling.handle + String(handle.suffix(9))), 2)
        try #require(try Lookup.parse(wrong).count == 1)
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(wrong, latest: live) }
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        let hit = try await turn.evaluate(page(handle, 2), latest: live)
        #expect(hit.missing == 0 && !turn.pendingPage)
        let reads = try turn.evidence().checked(for: turn.request).operations
        #expect(reads.count == 1 && reads.first?.target == chosen.location)
        let rows = (await live()).agentReceipts(claim.run.id).map(\.1)
        #expect(rows.count == 1 && rows.first?["actionKey"]?.text == reads.first?.fingerprint)
        let wire = try turn.plan(.reply, model: f.model).input.reviewableText()
        #expect(wire.contains("record-\(key)-2") && !wire.contains("record-\(sibling.id)-"))
    }

    @Test(arguments: [("exactly", 1, true), ("the first", 1, true), ("at most", 1, false), ("exactly", 3, false)])
    func prefixAfterStop(_ phrase: String, _ returned: Int, _ gap: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, "Read \(phrase) 3 rows of Cedar desk.")
        var turn = seed
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        _ = try turn.plan(.lookup, model: f.model)
        let handle = try #require(turn.offers.first { $0.op == "read_operation" }?.handle)
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(page(handle, 4), latest: live) }
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        let hit = try await turn.evaluate(page(handle, returned), latest: live)
        #expect((hit.missing > 0) == gap)
        if turn.needsLookup {
            _ = try turn.plan(.lookup, model: f.model)
            let stop = try await turn.evaluate(#"{"action":"answer"}"#, latest: live)
            #expect(stop.answer && (stop.missing > 0) == gap)
        }
        let saved = try turn.evidence()
        var resumed = try await TurnSession(turn.request, latest: live, work: claim.run, model: f.model,
            registry: ContinuityConversation(fixture: f).registry, base: turn.base, recovering: true,
            componentStore: store, componentHost: f.service.host)
        try await resumed.restore(saved, latest: live)
        for var session in [turn, resumed] {
            let reply = try session.plan(.reply, model: f.model)
            let wire = try reply.input.reviewableText()
            #expect(wire.contains("record-loans-\(returned)") && !wire.contains("record-loans-\(returned + 1)"))
            #expect(reply.coverage.verified == 1 && (reply.coverage.missing > 0) == gap)
        }
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
    }
}
