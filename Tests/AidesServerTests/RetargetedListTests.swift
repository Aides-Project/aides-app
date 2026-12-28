import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct RetargetedListTests {
    enum Amendment: CaseIterable, Sendable {
        case title, identifier, sibling, unavailable, reuse, messageOnly, conflict, unpicked, overLimit, mixed

        var menu: Bool { self == .sibling || self == .unavailable || self == .overLimit }
        var replace: Bool { self == .title || self == .identifier || self == .sibling }

        var initial: String {
            if menu { return "Read the first two rows of Roster · Arrivals." }
            if self == .identifier { return "Check record ID P17 in Roster." }
            return "Find the record titled Birch in Roster."
        }

        var update: String {
            switch self {
            case .title, .unpicked: return "Find the record titled Maple in Roster."
            case .mixed: return "Check record ID P19 in Roster."
            case .overLimit: return "Read exactly three rows of Roster · Departures."
            case .identifier: return "在 Roster 里查编号 P19。"
            case .sibling, .unavailable: return "Read the first two rows of Roster · Departures only."
            case .reuse: return "Use only the records already returned. Do not read again."
            case .messageOnly: return "Use only this message. Ignore the previous results."
            case .conflict: return "Do not read again. Find the record titled Maple in Roster."
            }
        }

        func read(_ handle: String, changed: Bool, limit: Int = 2) -> String {
            let predicate: String
            if menu { predicate = "" }
            else if self == .identifier { predicate = changed ? #","ids":["P19"]"# : #","ids":["P17"]"# }
            else { predicate = changed ? #","filter":{"title":"Maple"}"# : #","filter":{"title":"Birch"}"# }
            return #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":\#(limit)\#(predicate)}}]}"#
        }
    }

    // Full menu names distinguish sibling pages. Literal selectors use
    // a single list because an account name alone must not choose a table.
    private func install(_ change: Amendment, _ chat: ContinuityConversation) async throws -> UUID {
        let area = try #require(chat.fixture.chat.areaID)
        let tables = change.menu ? ["arrivals", "departures"] : ["arrivals"]
        let grants = change == .unavailable ? ["arrivals"] : tables
        return try await chat.service.store.update { state in
            let manifest = """
            {"id":"visitor","name":"Roster","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0",
             "connectors":[{"id":"desk","name":"Desk","entry":"connector/desk.json"}]}
            """
            let collections = tables.map {
                #"{"id":"\#($0)","schema":{"type":"object","properties":{"title":{"type":"string"},"note":{"type":"string"}}}}"#
            }
            let selectors = change.menu ? "" : #","filter":{"type":"object"},"ids":{"type":"array","items":{"type":"string"}}"#
            let operations = tables.map { key in
                """
                {"id":"\(key)","name":"\(key.capitalized)","description":"List \(key)",
                 "input":{"type":"object","properties":{"limit":{"type":"integer"}\(selectors)},"required":["limit"]},
                 "output":{"type":"object"},"availability":["agent"],"effects":["read"],
                 "execution":{"adapter":"storage","collection":"\(key)","action":"list"}}
                """
            }
            let connector = """
            {"datasets":[{"id":"badges","version":1,"collections":[\(collections.joined(separator:","))]}],
             "operations":[\(operations.joined(separator:","))]}
            """
            let files = ["component.json": Data(manifest.utf8), "connector/desk.json": Data(connector.utf8)]
            try chat.registry.install(LocalImport(source: "fixture", files: files), state: &state)
            let pack = try #require(state.installed?.values.first { $0.manifest.id == "visitor" })
            state.components.areaMembers?[area, default: []].append(pack.storageKey)
            let binding = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "desk")
            let definition = try #require(pack.definition(binding))
            let schema = try #require(definition["datasets"]?.list.first)
            var data = ComponentDataset(area: area, name: "Visitors", definition: schema, manager: pack.installation)
            // Only the returned records contain these markers, never the
            // initial request, the amendment or the operation metadata.
            for key in tables {
                let first = key == "arrivals" ? "OLD-71" : "NEW-96"
                let second = change.menu ? "SIDE-54" : "NEW-96"
                data.records[key] = [
                    .object(["id": .string("P17"), "title": .string("Birch"), "note": .string(first)]),
                    .object(["id": .string("P19"), "title": .string("Maple"), "note": .string(second)]),
                    .object(["id": .string("P21"), "title": .string("Aspen"), "note": .string("OUT-42")])
                ]
            }
            state.components.datasets[data.id] = data
            try state.bind(binding)
            state.components.settings[binding.id] = .object(["dataset": .id(data.id),
                "operations": .array(grants.map { .string($0) })])
            state.revise()
            return binding.id
        }
    }

    @Test(arguments: Amendment.allCases, [false, true])
    func pairedListCorrection(_ change: Amendment, _ recovering: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let binding = try await install(change, chat)
        var selected = TurnSelection(revision: (await live()).contextRevision ?? 0)
        selected.modelID = f.model.id
        selected.lookup = true
        if change != .unpicked { selected.approved = [binding] }
        let claim = try await chat.submit(change.initial, selection: selected)
        let initial = await live()
        let pin = try #require(initial.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: initial)
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        let expected = change.menu && change != .unavailable ? ["arrivals", "departures"] : ["arrivals"]
        try #require(Set(turn.catalog.operations.map(\.id)) == Set(expected))
        try #require(turn.catalog.operations.allSatisfy { $0.explicit == (change != .unpicked) && $0.binding.id == binding })
        _ = try turn.prepareLookup(model: f.model)
        let first = try #require(turn.offers.first { $0.name.hasPrefix("Roster · Arrivals [") })
        _ = try await turn.evaluate(change.read(first.handle, changed: false), latest: live)
        let saved = try turn.evidence()
        let before = try turn.plan(.reply, model: f.model)
        let original = try before.input.reviewableText()
        try #require(original.contains("OLD-71") && !original.contains("NEW-96"))
        let firstKey = try #require(before.fittedReads?.reads.first?.fingerprint)
        try #require((await live()).agentReceipts(claim.run.id).first?.1["actionKey"]?.text == firstKey)

        try await f.sendFollowUp(to: claim, mode: .steer, change.update)
        let state = await live()
        let active = try #require(state.context.requests[claim.run.id])
        let amendment = active.steering
        try #require(amendment.entries.map(\.text) == [change.update])
        if change == .reuse {
            try before.fittedReads?.validate(amendment)
        } else {
            #expect(throws: ApprovalExpired.self) { try before.fittedReads?.validate(amendment) }
        }
        if recovering {
            turn = try await TurnSession(active, latest: live, work: claim.run, model: f.model,
                registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
            try await turn.restore(saved, latest: live)
        }
        _ = try turn.syncSteering(in: state)
        let pending = try turn.plan(.reply, model: f.model).incorporating(amendment, model: f.model)
        let text = try pending.input.reviewableText()
        #expect(text.contains("OLD-71") == (change == .reuse))
        #expect(!text.contains("NEW-96") && !text.contains("OUT-42"))
        #expect(pending.fittedReads?.reads.first?.fingerprint == (change == .reuse ? firstKey : nil))
        #expect(turn.needsReplacementRead == change.replace)
        try #require((await live()).agentReceipts(claim.run.id).count == 1)
        guard change.replace else {
            if change == .reuse || change == .messageOnly { #expect(amendment.noLookup && !turn.needsLookup) }
            if turn.needsLookup, case .request = try turn.prepareLookup(model: f.model) {
                if let offered = turn.offers.first(where: { $0.op == "read_operation" }) {
                    Issue.record("The amendment does not permit a new read")
                    await #expect(throws: LookupFailure.self) {
                        try await turn.evaluate(change.read(offered.handle, changed: true), latest: live)
                    }
                }
            }
            #expect((await live()).agentReceipts(claim.run.id).count == 1)
            return
        }

        // Both live replanning and restoration must afford one validated
        // replacement within the original budget, never another old read.
        try #require(!amendment.noLookup && turn.needsLookup)
        guard case .request(let raw) = try turn.prepareLookup(model: f.model) else {
            Issue.record("A precise correction within the original grant needs a new lookup opportunity")
            return
        }
        let next = try raw.incorporating(amendment, model: f.model)
        try DispatchPolicy(claim: claim, model: f.model, plan: next, registry: chat.registry).validate(state)
        #expect(try !next.input.reviewableText().contains("OLD-71"))
        let list = change.menu ? "departures" : "arrivals"
        let target = try #require(turn.catalog.operations.first { $0.id == list })
        let offers = turn.offers.filter { $0.op == "read_operation" }
        try #require(offers.count == 1 && offers[0].handle.hasPrefix(target.handle + "-"))
        let handle = offers[0].handle
        let stale = change.menu ? first.handle : handle
        await #expect(throws: LookupFailure.self) {
            try await turn.evaluate(change.read(stale, changed: false), latest: live)
        }
        try #require((await live()).agentReceipts(claim.run.id).count == 1)
        _ = try await turn.evaluate(change.read(handle, changed: true), latest: live)
        let final = try turn.plan(.reply, model: f.model).incorporating(amendment, model: f.model)
        let body = try final.input.reviewableText()
        #expect(body.contains("NEW-96") && !body.contains("OLD-71") && !body.contains("OUT-42"))
        let replacement = try #require(final.fittedReads?.reads.first)
        #expect(final.fittedReads?.reads.count == 1 && replacement.target == target.location)
        #expect(replacement.fingerprint != firstKey)
        let done = await live()
        let rows = done.agentReceipts(claim.run.id).map(\.1)
        #expect(rows.count == 2 && rows.allSatisfy { $0["binding"]?.uuid == binding })
        #expect(Set(rows.compactMap { $0["actionKey"]?.text }) == [firstKey, replacement.fingerprint])
        try DispatchPolicy(claim: claim, model: f.model, plan: final, registry: chat.registry).validate(done)

        // A second restart keeps the new result, not the withdrawn receipt.
        let updated = try turn.evidence()
        var restored = try await TurnSession(active, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
        try await restored.restore(updated, latest: live)
        let replay = try restored.plan(.reply, model: f.model).incorporating(amendment, model: f.model)
        let again = try replay.input.reviewableText()
        #expect(again.contains("NEW-96") && !again.contains("OLD-71"))
        #expect(replay.fittedReads?.reads.map(\.fingerprint) == [replacement.fingerprint])
        #expect(!restored.needsReplacementRead)
        #expect((await live()).agentReceipts(claim.run.id).count == 2)
    }
}
