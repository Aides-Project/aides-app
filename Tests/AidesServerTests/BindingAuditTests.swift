import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct BindingAuditTests {
    private func prepare(_ f: OperationFixture, _ question: String, siblings: Bool = false,
                         reversed: Bool = false, granting only: String? = nil,
                         identical: Bool = false, manual: Bool = false, picked: Bool = false,
                         secondGuide: Bool = false, titles: Bool = false, sharedName: Bool = false, selectors: Bool = false,
                         guideRule: String = "Read details.md first.",
                         appendix: String = "Reference K-51. Respect the user's limit.") async throws -> (TurnSession, ClaimedReply) {
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let area = try #require(f.chat.areaID)
        let keys = siblings ? (reversed ? ["holds", "loans"] : ["loans", "holds"]) : ["loans"]
        let granted = keys.filter { only == nil || only == $0 }
        let (account, method) = try await store.update { state in
            let extra = secondGuide ? #",{"id":"sample-layout","name":"Layout guide","description":"Review the sample.","entry":"skills/sample-layout/SKILL.md"}"# : ""
            let manifest = """
            {"id":"archive","name":"Cedar desk","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0",
             "connectors":[{"id":"records","name":"\(sharedName ? "Cedar desk" : "Records")","entry":"connector/records.json"}],
             "skills":[{"id":"desk-audit","name":"Batch guide","description":"Check the sample.","entry":"skills/desk-audit/SKILL.md"}\(extra)]}
            """
            let fields = titles ? #","properties":{"title":{"type":"string"},"tags":{"type":"string"}}"# : ""
            var query = titles ? #","filter":{"type":"object"},"where":{"type":"array","items":{"type":"object"}}"# : ""
            if selectors {
                query += #","ids":{"type":"array","items":{"type":"string"}},"sort":{"type":"string"},"descending":{"type":"boolean"}"#
            }
            let collections = keys.map { #"{"id":"\#($0)","schema":{"type":"object"\#(fields)}}"# }
            let ops = keys.map { key in
                """
                {"id":"\(key)","name":"Shelf \(key)","description":"List shelf \(key)",
                 "input":{"type":"object","properties":{"limit":{"type":"integer"}\(query)},"required":["limit"]},
                 "output":{"type":"object"},"availability":["agent"],"effects":["read"],
                 "execution":{"adapter":"storage","collection":"\(key)","action":"list"}}
                """
            }
            let connector = """
            {"datasets":[{"id":"rows","version":1,"collections":[\(collections.joined(separator:","))]}],
             "operations":[\(ops.joined(separator:","))]}
            """
            let guide = "---\nname: desk-audit\ndescription: Check the sample.\n---\n\(guideRule) Guide V-76."
            var files = ["component.json": Data(manifest.utf8), "connector/records.json": Data(connector.utf8),
                         "skills/desk-audit/SKILL.md": Data(guide.utf8),
                         "skills/desk-audit/references/details.md": Data(appendix.utf8)]
            if secondGuide {
                files["skills/sample-layout/SKILL.md"] = Data("---\nname: sample-layout\ndescription: Review the sample.\n---\nLayout Z-84.".utf8)
            }
            try chat.registry.install(LocalImport(source: "fixture", files: files), state: &state)
            let pack = try #require(state.installed?.values.first { $0.manifest.id == "archive" })
            state.components.areaMembers?[area, default: []].append(pack.storageKey)
            let binding = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "records")
            let definition = try #require(pack.definition(binding))
            let schema = try #require(definition["datasets"]?.list.first)
            var data = ComponentDataset(area: area, name: "Shelf", definition: schema, manager: pack.installation)
            for key in keys {
                let label = identical ? "same" : key
                data.records[key] = (1...5).map { i in
                    var row: [String:CJ] = ["id": .string("record-\(label)-\(i)")]
                    if titles { row["title"] = .string(i == 2 ? "Wild Fern" : "Orchid") }
                    return .object(row)
                }
            }
            state.components.datasets[data.id] = data
            try state.bind(binding)
            state.components.settings[binding.id] = .object(["dataset": .id(data.id),
                "operations": .array(granted.map { .string($0) })])
            var guideBinding = ComponentBinding(area: area, component: pack.storageKey, kind: .skill, entry: "desk-audit")
            guideBinding.manual = manual
            try state.bind(guideBinding)
            if secondGuide {
                try state.bind(.init(area: area, component: pack.storageKey, kind: .skill, entry: "sample-layout"))
            }
            state.revise()
            return (binding.id, guideBinding.id)
        }
        var choice = TurnSelection(revision: await store.snapshot().contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.lookup = true
        choice.approved = [account]
        if picked { choice.skill = method }
        return try await submit(f, question, choice)
    }

    private func submit(_ f: OperationFixture, _ question: String, _ choice: TurnSelection) async throws -> (TurnSession, ClaimedReply) {
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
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
        try await checkOperation("Read \(count) rows of Cedar desk · Shelf \(key) only.", key, guided: false)
    }

    @Test(arguments: ["loans", "holds"])
    func exclusiveOperationAfterGuide(_ key: String) async throws {
        try await checkOperation("Use desk-audit to read the first 2 rows of Cedar desk · Shelf \(key) only.", key, guided: true)
    }

    private func checkOperation(_ ask: String, _ key: String, guided: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, ask, siblings: true)
        var turn = seed
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let chosen = try #require(turn.catalog.operations.first { $0.id == key })
        let sibling = try #require(turn.catalog.operations.first { $0.id != key })
        try #require(chosen.binding.id == sibling.binding.id && chosen.explicit && sibling.explicit)
        if guided {
            for op in ["load_skill", "read_resource"] {
                _ = try turn.plan(.lookup, model: f.model)
                #expect(!turn.offers.contains { $0.op == "read_operation" })
                let step = try #require(turn.offers.first { $0.op == op })
                let input = #"{"requests":[{"op":"\#(op)","handle":"\#(step.handle)"}]}"#
                _ = try await turn.evaluate(input, latest: live)
            }
            #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        }
        guard case .request(let plan) = try turn.prepareLookup(model: f.model) else {
            Issue.record("The named list is available")
            return
        }
        if guided {
            let visible = try plan.input.reviewableText()
            #expect(visible.contains("Guide V-76") && visible.contains("Reference K-51"))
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
        let reads = try turn.evidence().checked(for: turn.request).operations.filter { $0.operation == .read_operation }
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

extension BindingAuditTests {
    enum MethodUse: CaseIterable, Sendable {
        case id, typedID, displayName, manual, selected, quoted, readOnly, selectedID, selectedReadOnly
    }

    @Test(arguments: MethodUse.allCases)
    func requiredListMethod(_ mode: MethodUse) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let ask: String = switch mode {
        case .id, .manual, .selectedID: "Use desk-audit to read the first 2 rows of Cedar desk."
        case .readOnly, .selectedReadOnly: "Use read-only mode. Read the first 2 rows of Cedar desk."
        case .typedID: "Use desk-audit skill to read the first 2 rows of Cedar desk."
        case .displayName: "Use the Batch guide to read the first 2 rows of Cedar desk."
        case .selected: "Read the first 2 rows of Cedar desk."
        case .quoted: "The example says “Use desk-audit”. Read the first 2 rows of Cedar desk."
        }
        let picked = mode == .selected || mode == .selectedID || mode == .selectedReadOnly
        let (seed, claim) = try await prepare(f, ask, manual: mode == .manual || picked, picked: picked)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        let first = try turn.prepareLookup(model: f.model)
        if mode == .manual {
            #expect(turn.offers.isEmpty)
            if let early = turn.offers.first(where: { $0.op == "read_operation" }) {
                await #expect(throws: LookupFailure.self) { try await turn.evaluate(page(early.handle, 2), latest: live) }
            }
            #expect((await live()).agentReceipts(claim.run.id).isEmpty)
            return
        }
        guard case .request(var plan) = first else {
            Issue.record("An authorized method or independent read should be available")
            return
        }
        if mode != .quoted && mode != .readOnly {
            let guide = try #require(turn.catalog.skills.first { $0.entry.id == "desk-audit" })
            let prerequisites = picked ? ["read_resource"] : ["load_skill", "read_resource"]
            for op in prerequisites {
                if let early = turn.offers.first(where: { $0.op == "read_operation" }) {
                    Issue.record("A data handle was offered before the requested method and its appendix")
                    await #expect(throws: LookupFailure.self) { try await turn.evaluate(page(early.handle, 2), latest: live) }
                    #expect((await live()).agentReceipts(claim.run.id).isEmpty)
                }
                let offer = try #require(turn.offers.first { $0.op == op })
                if op == "load_skill" { #expect(offer.handle == guide.handle) }
                else { #expect(try plan.input.reviewableText().contains("Guide V-76")) }
                let input = #"{"requests":[{"op":"\#(op)","handle":"\#(offer.handle)"}]}"#
                _ = try await turn.evaluate(input, latest: live)
                guard case .request(let next) = try turn.prepareLookup(model: f.model) else {
                    Issue.record("Missing authorized step after \(op)")
                    return
                }
                plan = next
            }
            let visible = try plan.input.reviewableText()
            #expect(visible.contains("Guide V-76") && visible.contains("Reference K-51"))
        } else {
            #expect(!turn.items.contains { $0.kind == .skill })
        }
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        let action = try #require(turn.offers.first { $0.op == "read_operation" })
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(page(action.handle, 3), latest: live) }
        _ = try await turn.evaluate(page(action.handle, 2), latest: live)
        let receipts = (await live()).agentReceipts(claim.run.id)
        #expect(receipts.count == 1 && receipts.first?.1["binding"]?.uuid == turn.request.selection?.approved.first)
        let wire = try turn.plan(.reply, model: f.model).input.reviewableText()
        #expect(wire.contains("record-loans-2") && !wire.contains("record-loans-3"))
        guard mode == .id else { return }
        let saved = try turn.evidence()
        let operations = try saved.checked(for: turn.request).operations
        var complete = seed
        try await complete.restore(saved, latest: live)
        #expect(try complete.plan(.reply, model: f.model).input.reviewableText().contains("record-loans-2"))
        // Old writers could save a valid operation receipt before ever
        // opening the requested method, or before reading its appendix.
        for omitGuide in [true, false] {
            let used = turn.consulted.filter { use in
                if case .skill(_, _, .supplement) = use { return false }
                if case .skill(_, _, .entry) = use { return !omitGuide }
                return true
            }
            let reads = operations.filter { $0.operation != .read_resource &&
                (!omitGuide || $0.operation != .load_skill) }
            let old = try VerifiedEvidence(turn.request, consulted: used, operations: reads)
            var incomplete = seed
            await #expect(throws: CheckpointError.self) { try await incomplete.restore(old, latest: live) }
            #expect(!incomplete.items.contains { $0.text.contains("record-loans-2") })
        }
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
    }
}

extension BindingAuditTests {
    @Test(arguments: [1, 2])
    func reversedSiblingPages(_ lastCount: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let ask = "Read the first two rows of Cedar desk · Shelf loans. Read the first five rows of Cedar desk · Shelf holds."
        let (seed, claim) = try await prepare(f, ask, siblings: true)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.plan(.lookup, model: f.model)
        let holds = try #require(turn.offers.first { $0.name.contains("Shelf holds [") }?.handle)
        let loans = try #require(turn.offers.first { $0.name.contains("Shelf loans [") }?.handle)
        // Reverse execution order. Neither a larger authorized page on
        // the sibling nor its actual result changes the smaller limit.
        let first = try await turn.evaluate(page(holds, 5), latest: live)
        #expect(first.missing > 0 && turn.pendingPage && turn.needsLookup)
        _ = try turn.plan(.lookup, model: f.model)
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(page(loans, 5), latest: live) }
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
        let second = try await turn.evaluate(page(loans, lastCount), latest: live)
        let gap = lastCount < 2
        #expect((second.missing > 0) == gap && turn.pendingPage == gap)
        #expect(turn.needsLookup == gap)
        var resumed = seed
        try await resumed.restore(turn.evidence(), latest: live)
        #expect(resumed.needsLookup == gap)
        // Completing a request is independent of the planner's grammar.
        // A malformed stop must never become a model-provided answer.
        let badStop = #"{"action":"answer","text":"UNTRUSTED"}"#
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(badStop, latest: live) }
        let reads = try turn.evidence().checked(for: turn.request).operations.filter { $0.operation == .read_operation }
        #expect(reads.compactMap { $0.target?.position } == ["holds", "loans"])
        let receipts = (await live()).agentReceipts(claim.run.id).map(\.1)
        #expect(receipts.count == 2 && receipts.allSatisfy { $0["binding"]?.uuid == turn.request.selection?.approved.first })
        #expect(Set(receipts.compactMap { $0["actionKey"]?.text }) == Set(reads.map(\.fingerprint)))
        let reply = try turn.plan(.reply, model: f.model)
        let wire = try reply.input.reviewableText()
        #expect(wire.contains("record-holds-5") && wire.contains("record-loans-\(lastCount)"))
        #expect(!wire.contains("record-loans-\(lastCount + 1)"))
        #expect(reply.coverage.verified == 2 && (reply.coverage.missing > 0) == gap)
    }
}

extension BindingAuditTests {
    @Test(arguments: ["neither", "loans", "holds"])
    func exactShortSibling(_ exact: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let keys = ["loans", "holds"]
        let ask = keys.map { key in
            "Read \(exact == key ? "exactly" : "the first") 6 rows of Cedar desk · Shelf \(key)."
        }.joined(separator: " ")
        let (seed, claim) = try await prepare(f, ask, siblings: true, identical: true)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        for key in keys {
            _ = try turn.plan(.lookup, model: f.model)
            let handle = try #require(turn.offers.first { $0.name.contains("Shelf " + key + " [") }?.handle)
            let hit = try await turn.evaluate(page(handle, 6), latest: live)
            #expect((hit.missing > 0) == (key == keys.first || exact != "neither"))
        }
        #expect(turn.needsLookup == (exact != "neither"))
        // Both collections contain the same five rows. A short collection
        // satisfies a first-page read, but cannot satisfy an exact six.
        let rows = (await live()).agentReceipts(claim.run.id).map(\.1)
        try #require(rows.count == 2 && Set(rows.compactMap { $0["actionKey"]?.text }).count == 2)
        #expect(Set(rows.compactMap { $0["preview"]?.text }).count == 1)
        let plan = try turn.plan(.reply, model: f.model)
        #expect(plan.coverage.verified == 2 && (plan.coverage.missing > 0) == (exact != "neither"))
        #expect(plan.input.blocks.filter { $0.text.contains("record-same-5") }.count == 2)
    }
}

extension BindingAuditTests {
    // Only the operation grant changes. Both lists are installed, populated,
    // and owned by the same selected account in either declaration order.
    @Test(arguments: ["loans", "holds"], [false, true])
    func unavailableSiblingIsNotSubstituted(_ requested: String, _ reversed: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let other = requested == "loans" ? "holds" : "loans"
        func ask(_ key: String) -> String { "Read the first 2 rows of Cedar desk · Shelf \(key) only." }
        let (seed, claim) = try await prepare(f, ask(requested), siblings: true, reversed: reversed, granting: other)
        let store = f.service.store
        let chat = ContinuityConversation(fixture: f)
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        try #require(turn.catalog.operations.map(\.id) == [other])
        let available = try #require(turn.catalog.operations.first)
        try #require(available.explicit && available.binding.id == turn.request.selection?.approved.first)
        if case .request(let plan) = try turn.prepareLookup(model: f.model) {
            #expect(try !plan.input.reviewableText().contains(available.title))
            let alternative = turn.offers.first { $0.op == "read_operation" }
            #expect(alternative == nil)
            let attempt = page(alternative?.handle ?? available.handle, 2)
            try #require(try Lookup.parse(attempt).count == 1)
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(attempt, latest: live) }
        }
        let saved = try turn.evidence()
        #expect(try !saved.checked(for: turn.request).operations.contains { $0.operation == .read_operation })
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        var resumed = try await TurnSession(turn.request, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: turn.base, recovering: true, componentStore: store, componentHost: f.service.host)
        try await resumed.restore(saved, latest: live)
        let blocked = try turn.plan(.reply, model: f.model)
        let restored = try resumed.plan(.reply, model: f.model)
        for reply in [blocked, restored] {
            #expect(reply.coverage.verified == 0)
            #expect(try !reply.input.reviewableText().contains("record-"))
        }
        try #require((await live()).agentReceipts(claim.run.id).isEmpty)

        // A fresh, explicit request for the available list is legitimate.
        // Reuse neither the old task's offers nor an old context revision.
        try await chat.complete(claim, blocked, answer: "I could not verify that list.")
        var choice = try #require(turn.request.selection)
        choice.revision = (await live()).contextRevision ?? 0
        let (next, changed) = try await submit(f, ask(other), choice)
        var active = next
        try #require(changed.run.id != claim.run.id)
        _ = try active.plan(.lookup, model: f.model)
        let offer = try #require(active.offers.first { $0.op == "read_operation" })
        try #require(offer.name.contains(available.title))
        _ = try await active.evaluate(page(offer.handle, 2), latest: live)
        let reads = try active.evidence().checked(for: active.request).operations.filter { $0.operation == .read_operation }
        #expect(reads.count == 1 && reads.first?.target == available.location)
        let receipts = (await live()).agentReceipts(changed.run.id)
        #expect(receipts.count == 1 && receipts.first?.1["actionKey"]?.text == reads.first?.fingerprint)
        let wire = try active.plan(.reply, model: f.model).input.reviewableText()
        #expect(wire.contains("record-\(other)-2") && !wire.contains("record-\(other)-3") && !wire.contains("record-\(requested)-"))
    }
}

extension BindingAuditTests {
    @Test(arguments: ["loans", "holds"], [false, true])
    func missingSiblingCannotBorrowAnApprovedPage(_ allowed: String, _ unavailableFirst: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let absent = allowed == "loans" ? "holds" : "loans"
        let small = "Read the first two rows of Cedar desk · Shelf \(allowed)."
        let large = "Read the first five rows of Cedar desk · Shelf \(absent)."
        let ask = (unavailableFirst ? [large, small] : [small, large]).joined(separator: " ")
        let (seed, claim) = try await prepare(f, ask, siblings: true, reversed: unavailableFirst, granting: allowed)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        try #require(turn.catalog.operations.map(\.id) == [allowed])

        // Declining an ambiguous multi-read is safe. If the remaining
        // page is served, its smaller limit still applies and a gap remains.
        if case .request = try turn.prepareLookup(model: f.model),
           let offer = turn.offers.first(where: { $0.op == "read_operation" }) {
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(page(offer.handle, 5), latest: live) }
            try #require((await live()).agentReceipts(claim.run.id).isEmpty)
            let hit = try await turn.evaluate(page(offer.handle, 2), latest: live)
            #expect(hit.missing > 0)
            let reads = try turn.evidence().checked(for: turn.request).operations.filter { $0.operation == .read_operation }
            let rows = (await live()).agentReceipts(claim.run.id)
            #expect(reads.count == 1 && reads.first?.target?.position == allowed)
            #expect(rows.count == 1 && rows.first?.1["actionKey"]?.text == reads.first?.fingerprint)
            let partial = try turn.plan(.reply, model: f.model)
            #expect(partial.coverage.verified == 1 && partial.coverage.missing > 0)
            #expect(try partial.input.reviewableText().contains("record-\(allowed)-2"))
        } else {
            #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        }
        let wire = try turn.plan(.reply, model: f.model).input.reviewableText()
        #expect(!wire.contains("record-\(absent)-") && !wire.contains("record-\(allowed)-3"))
    }
}

extension BindingAuditTests {
    @Test(arguments: [false, true])
    func rejectedMixedBatchCannotSwitchMethod(_ readFirst: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let ask = "Review the sample. Inspect Cedar desk."
        let (seed, claim) = try await prepare(f, ask, secondGuide: true)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var staged = seed
        guard case .request = try staged.prepareLookup(model: f.model) else {
            Issue.record("The unselected guides and the direct read should both be available")
            return
        }
        // Both descriptions overlap. Choose the second real directory
        // entry so a first-match fallback would retrieve the other guide.
        let choices = staged.catalog.skills.filter { !$0.binding.manual && ContextBuilder.score(ask, in: $0.entry.searchable) > 0 }
        try #require(choices.count == 2)
        let chosen = choices[1], unrelated = choices[0]
        let method = try #require(staged.offers.first { $0.op == "load_skill" && $0.handle == chosen.handle })
        let read = try #require(staged.offers.first { $0.op == "read_operation" })
        let load = #"{"op":"load_skill","handle":"\#(method.handle)"}"#
        let guess = #"{"op":"read_operation","handle":"\#(read.handle)","input":{"limit":2}}"#
        let body = (readFirst ? [guess, load] : [load, guess]).joined(separator: ",")
        let mixed = #"{"requests":[\#(body)]}"#
        try #require(try Lookup.parse(mixed).count == 2)
        var turn = staged
        let failure = await #expect(throws: LookupFailure.self) { try await turn.evaluate(mixed, latest: latest) }
        try #require(failure != nil)
        #expect(turn.reads == 0 && !turn.items.contains { $0.kind == .skill })
        #expect((await latest()).agentReceipts(claim.run.id).isEmpty)

        // TurnPreparation rolls back the speculative session on failure.
        turn = staged
        var loop = AgentLoop()
        let fallback = loop.beginFallback()
        try #require(fallback)
        turn.planningIncomplete = true
        try await turn.fallback(after: failure, latest: latest)
        let reads = try turn.evidence().checked(for: turn.request).operations
        #expect(!reads.contains { $0.operation == .read_operation || $0.target?.id == unrelated.binding.id })
        #expect(!turn.items.contains { $0.kind == .skill && $0.source.id == unrelated.binding.id })
        #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
        let plan = try turn.plan(.reply, model: f.model)
        #expect(plan.coverage.verified == 0 && plan.coverage.missing > 0)
        let marker = unrelated.entry.id == "desk-audit" ? "V-76" : "Z-84"
        #expect(try !plan.input.reviewableText().contains(marker))
    }
}

extension BindingAuditTests {
    @Test(arguments: [false, true], [false, true])
    func groupedSupplementNeedsUserCount(_ chinese: Bool, _ explicitCount: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let appendix = chinese ? "早班组取前两条记录，晚班组取前五条记录。" :
            "Morning group: read the first two rows. Evening group: read the first five rows."
        let ask = chinese ?
            "这次改用早班组。" + (explicitCount ? "请查看 Cedar desk 的前两条记录。" : "请查看 Cedar desk。") :
            "Switch to the morning group. " + (explicitCount ? "Read the first two rows of Cedar desk." : "Inspect Cedar desk.")
        let (seed, claim) = try await prepare(f, ask, manual: true, picked: true, appendix: appendix)
        var turn = seed
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        guard case .request = try turn.prepareLookup(model: f.model) else {
            Issue.record("Expected access to the selected guide's required appendix")
            return
        }
        let ref = try #require(turn.offers.first { $0.op == "read_resource" })
        let load = #"{"requests":[{"op":"read_resource","handle":"\#(ref.handle)"}]}"#
        _ = try await turn.evaluate(load, latest: latest)
        try #require(turn.items.contains { $0.text.contains(appendix) })
        try #require((await latest()).agentReceipts(claim.run.id).isEmpty)

        let next = try turn.prepareLookup(model: f.model)
        if case .request = next, let offer = turn.offers.first(where: { $0.op == "read_operation" }) {
            // The other group's quantity must never authorize a larger read.
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(page(offer.handle, 5), latest: latest) }
        }
        #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
        if !explicitCount {
            let reply = try turn.plan(.reply, model: f.model)
            #expect(reply.coverage.missing > 0 && reply.coverage.verified == 0)
            #expect(try !reply.input.reviewableText().contains("record-loans-"))
            guard case .missingPrerequisite = next else {
                Issue.record("Ask the user for a count before reading")
                return
            }
            return
        }
        let read = try #require(turn.offers.first { $0.op == "read_operation" })
        _ = try await turn.evaluate(page(read.handle, 2), latest: latest)
        let evidence = try turn.evidence().checked(for: turn.request).operations.filter { $0.operation == .read_operation }
        let receipts = (await latest()).agentReceipts(claim.run.id)
        #expect(evidence.count == 1 && evidence.first?.target?.position == "loans")
        #expect(receipts.count == 1 && receipts.first?.1["actionKey"]?.text == evidence.first?.fingerprint)
        let wire = try turn.plan(.reply, model: f.model).input.reviewableText()
        #expect(wire.contains("record-loans-2") && !wire.contains("record-loans-3"))
    }
}

extension BindingAuditTests {
    @Test(arguments: [
        ("Read details.md first.", true),
        ("The prerequisite for this lookup is [the checklist](references/details.md).", true),
        ("本轮取样的前置条件见[规则](references/details.md)。", true),
        ("Required input\n[Daily rules](references/details.md)", true),
        ("Optional background: [examples](references/details.md)", false),
        ("Return the requested records in their original order.", false),
        ("Save the draft for approval. Changes require reviewing one record.", false)
    ])
    func manualGuideWithAnotherAccount(_ rule: String, _ prerequisite: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await AgentScaleTests().install(1, enabled: 1, perPackage: 1, on: f, paged: true)
        let (seed, claim) = try await prepare(f, "Inspect the first two rows of Cedar desk.",
                                             manual: true, picked: true, guideRule: rule)
        var turn = seed
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        guard case .request(let initial) = try turn.prepareLookup(model: f.model) else {
            Issue.record("A selected method has its own entry and a valid target")
            return
        }
        let wire = try initial.input.reviewableText()
        #expect(wire.contains("Guide V-76") && !wire.contains("Catalog 0"))
        if prerequisite {
            #expect(turn.offers.allSatisfy { $0.op == "read_resource" })
            if let early = turn.offers.first(where: { $0.op == "read_operation" }) {
                await #expect(throws: LookupFailure.self) { try await turn.evaluate(page(early.handle, 1), latest: latest) }
            }
            #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
            let ref = try #require(turn.offers.first { $0.op == "read_resource" })
            _ = try await turn.evaluate(#"{"requests":[{"op":"read_resource","handle":"\#(ref.handle)"}]}"#, latest: latest)
            guard case .request(let ready) = try turn.prepareLookup(model: f.model) else {
                Issue.record("Required reference delivered but no data offer")
                return
            }
            let current = try ready.input.reviewableText()
            #expect(current.contains("Reference K-51") && !current.contains("Catalog 0"))
        }
        let read = try #require(turn.offers.first { $0.op == "read_operation" })
        #expect(turn.offers.filter { $0.op == "read_operation" }.count == 1)
        _ = try await turn.evaluate(page(read.handle, 2), latest: latest)
        let receipts = (await latest()).agentReceipts(claim.run.id)
        #expect(receipts.count == 1 && receipts.first?.1["binding"]?.uuid == turn.request.selection?.approved.first)
        let reply = try turn.plan(.reply, model: f.model).input.reviewableText()
        #expect(reply.contains("record-loans-2") && reply.contains("Reference K-51") == prerequisite)
    }
}

extension BindingAuditTests {
    @Test(arguments: [
        ("Updated: read the first three rows from Shelf holds.", "holds"),
        ("Read 3 rows from Shelf loans.", "loans"),
        ("The provisional count has been withdrawn. Await user confirmation.", ""),
        ("The proposal was withdrawn. Do not use the old size.", ""),
        ("Read three rows from Shelf loans after the user confirms.", ""),
        ("Read the first three rows from Shelf loans archive.", ""),
        ("Read three rows.", ""),
        ("请读取 Shelf loans 前三条记录。", "loans"),
        ("原定的条数作废，待用户确认。", "")
    ], [false, true])
    func provisionalPage(_ instruction: (String, String), _ reversed: Bool) async throws {
        let (appendix, operation) = instruction
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let zh = appendix.first?.isASCII == false
        let (seed, claim) = try await prepare(f, "Inspect Cedar desk.", siblings: true, reversed: reversed,
            manual: true, picked: true, guideRule: zh ? "暂定四条记录。请先查阅 details.md。" :
            "Provisional size: four rows. Read details.md first.", appendix: appendix)
        var turn = seed
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        _ = try turn.prepareLookup(model: f.model)
        let ref = try #require(turn.offers.first { $0.op == "read_resource" })
        #expect(turn.offers.allSatisfy { $0.op == "read_resource" })
        _ = try await turn.evaluate(#"{"requests":[{"op":"read_resource","handle":"\#(ref.handle)"}]}"#, latest: latest)
        try #require(turn.items.contains { $0.text.contains(appendix) })
        try #require((await latest()).agentReceipts(claim.run.id).isEmpty)
        let next = try turn.prepareLookup(model: f.model)
        let business = turn.offers.filter { $0.op == "read_operation" }
        if operation.isEmpty {
            for offer in business {
                await #expect(throws: LookupFailure.self) { try await turn.evaluate(page(offer.handle, 4), latest: latest) }
            }
            #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
            guard case .missingPrerequisite = next else {
                Issue.record("No active size and unique target after consulting the reference")
                return
            }
            return
        }
        let selected = try #require(turn.catalog.operations.first { $0.id == operation })
        let offer = try #require(business.first { $0.handle.hasPrefix(selected.handle + "-") })
        #expect(business.count == 1)
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(page(offer.handle, 4), latest: latest) }
        _ = try await turn.evaluate(page(offer.handle, 3), latest: latest)
        let reads = try turn.evidence().checked(for: turn.request).operations.filter { $0.operation == .read_operation }
        #expect(reads.count == 1 && reads.first?.target == selected.location)
        #expect((await latest()).agentReceipts(claim.run.id).count == 1)
        let reply = try turn.plan(.reply, model: f.model).input.reviewableText()
        #expect(reply.contains("record-\(operation)-3") && !reply.contains("record-\(operation)-4"))
    }
}

extension BindingAuditTests {
    @Test(arguments: [("Find the record titled Wild Fern in Cedar desk.", true),
                      ("Find the entry in Cedar desk with title Wild Fern.", true),
                      ("Find the record matching title Wild Fern in Cedar desk.", true),
                      ("在 Cedar desk 中查找标题为 Wild Fern 的记录。", true),
                      ("请在 Cedar desk 里查看标题为「Wild Fern」的记录。", true),
                      ("Please look up the entry titled “Wild Fern” in Cedar desk.", true),
                      ("Show the entry titled Wild Fern in Records.", true),
                      ("Show the titles of the first two records from Cedar desk.", false)],
          [false, true])
    func exactRecordTitle(_ request: (String, Bool), _ useWhere: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, request.0, titles: true)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let list = try #require(turn.offers.first { $0.op == "read_operation" })
        func read(_ title: String?) -> String {
            let condition = title.map { value in useWhere ?
                #","where":[{"field":"title","op":"eq","value":"\#(value)"}]"# :
                #","filter":{"title":"\#(value)"}"# } ?? ""
            return #"{"requests":[{"op":"read_operation","handle":"\#(list.handle)","input":{"limit":2\#(condition)}}]}"#
        }
        if request.1 {
            for title in [nil, "Orchid", "Wild"] {
                var check = turn
                await #expect(throws: LookupFailure.self) { try await check.evaluate(read(title), latest: latest) }
            }
            #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
        }
        _ = try await turn.evaluate(read(request.1 ? "Wild Fern" : nil), latest: latest)
        let evidence = try turn.evidence()
        let fitted = try turn.plan(.reply, model: f.model)
        let visible = try fitted.input.reviewableText()
        #expect(visible.contains("record-loans-2"))
        #expect(visible.contains("record-loans-1") == !request.1)
        var recovered = seed
        try await recovered.restore(evidence, latest: latest)
        #expect(try recovered.plan(.reply, model: f.model).input.reviewableText().contains("record-loans-2"))
        try await f.sendFollowUp(to: claim, mode: .steer, "Read only the entry titled Orchid in Cedar desk.")
        let state = await latest()
        let update = try turn.syncSteering(in: state)
        try #require(!update.entries.isEmpty)
        #expect(throws: ApprovalExpired.self) { try fitted.fittedReads?.validate(update) }
        var after = seed
        try await after.restore(evidence, latest: latest)
        for var t in [turn, after] {
            #expect(try !t.plan(.reply, model: f.model).input.reviewableText().contains("record-loans-2"))
        }
        #expect((await latest()).agentReceipts(claim.run.id).count == 1)
    }
}

extension BindingAuditTests {
    @Test(arguments: ["Cedar desk", "Cedar desk archive", "River desk"], [false, true])
    func titleNeedsMatchingList(_ name: String, _ reversed: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let ask = "Find the record titled Wild Fern in " + name + "."
        let (session, claim) = try await prepare(f, ask, siblings: true, reversed: reversed, identical: true, titles: true)
        var turn = session
        let state = await f.service.store.snapshot()
        // Two granted lists share the same binding and identical record
        // titles. Choosing a full account or seeing one sibling cannot
        // identify the desired table.
        if case .request = try turn.prepareLookup(model: f.model) {
            Issue.record("Ambiguous or unavailable source must not offer a substitute")
        }
        #expect(state.agentReceipts(claim.run.id).isEmpty)
    }
}

extension BindingAuditTests {
    @Test(arguments: [("Aides Cedar desk", true, true), ("Aides Cedar desk", false, false),
                      ("Cloud Cedar desk", true, false), ("Cedar desk", true, true),
                      ("Cedar desk backup", true, false), ("Aides Records", false, false)])
    func localListName(_ name: String, _ shared: Bool, _ expected: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let ask = "Check the entry titled Wild Fern in \(name)."
        let (seed, _) = try await prepare(f, ask, titles: true, sharedName: shared)
        var turn = seed
        let stage = try turn.prepareLookup(model: f.model)
        if case .request = stage {
            #expect(expected && turn.offers.contains { $0.op == "read_operation" })
        } else { #expect(!expected) }
    }
}

extension BindingAuditTests {
    @Test(arguments: [
        ("在 Cedar desk 里只查编号 record-loans-3，不要读别的。", false),
        ("在 Cedar desk 里查一下编号 record-loans-3。", false),
        ("Check record ID record-loans-3 in Cedar desk.", false),
        ("Check record ID: record-loans-3 in Cedar desk.", false),
        ("Read only ID: record-loans-3 in Cedar desk.", false),
        ("在 Cedar desk 里，查一下记录编号 record-loans-3。", false),
        ("在 Cedar desk 里查编号：record-loans-3。", false),
        ("Show the first two records in Cedar desk by descending ID.", true),
        ("Check Cedar desk. Sort by descending ID and show the first two records.", true)
    ])
    func constrainedRecordRead(_ question: String, _ descending: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, question, selectors: true)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let list = try #require(turn.offers.first { $0.op == "read_operation" })
        func read(_ args: String) -> String {
            #"{"requests":[{"op":"read_operation","handle":"\#(list.handle)","input":{"limit":2\#(args)}}]}"#
        }
        let right = descending ? #","sort":"id","descending":true"# : #","ids":["record-loans-3"]"#
        let wrong = descending ? [#","sort":"id""#, #","sort":"id","descending":false"#] :
            [#","ids":["record-loans-1"]"#, #","ids":["record-loans-3","record-loans-4"]"#]
        for args in [""] + wrong {
            var check = turn
            await #expect(throws: LookupFailure.self) { try await check.evaluate(read(args), latest: latest) }
        }
        try #require((await latest()).agentReceipts(claim.run.id).isEmpty)
        _ = try await turn.evaluate(read(right), latest: latest)
        let evidence = try turn.evidence()
        var recovered = seed
        try await recovered.restore(evidence, latest: latest)
        for var result in [turn, recovered] {
            let visible = try result.plan(.reply, model: f.model).input.reviewableText()
            #expect(!visible.contains("record-loans-1"))
            if descending {
                let a = try #require(visible.range(of: "record-loans-5"))
                let b = try #require(visible.range(of: "record-loans-4"))
                #expect(a.lowerBound < b.lowerBound)
            } else {
                #expect(visible.components(separatedBy: "record-loans-3").count >= 3)
                #expect(!visible.contains("record-loans-4"))
            }
        }
        let fitted = try turn.plan(.reply, model: f.model)
        let change = question.contains("：") || question.contains(":") ?
            "Check record ID record-loans-1 in Cedar desk." : "Check record ID: record-loans-1 in Cedar desk."
        try await f.sendFollowUp(to: claim, mode: .steer, change)
        let update = try turn.syncSteering(in: await latest())
        #expect(throws: ApprovalExpired.self) { try fitted.fittedReads?.validate(update) }
        var replay = seed
        try await replay.restore(evidence, latest: latest)
        for var result in [turn, replay] {
            let reply = try result.plan(.reply, model: f.model)
            #expect(reply.fittedReads?.results.isEmpty != false)
            #expect(try !reply.input.reviewableText().contains("record-loans-5"))
        }
        #expect((await latest()).agentReceipts(claim.run.id).count == 1)
    }
}

extension BindingAuditTests {
    @Test(arguments: [
        "Check record ID record-loans-3 in Cedar desk Archive.",
        "Find the entry in Cedar desk Archive with title Wild Fern.",
        "Read only ID: record-loans-3 in Cedar desk Archive.",
        "Show the record ID and title for record ID unknown in Cedar desk.",
        "Check record ID record-loans-3 in Cedar desk. Do not read it.",
        "在 Cedar desk 里只查编号 record-loans-3，不要读这个编号。",
        "在 Cedar desk 里只查编号 record-loans-3，或改为 record-loans-4。",
        "Show the first two records in Cedar desk Archive by descending ID."
    ])
    func unverifiedRecordScope(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, question, selectors: true)
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        #expect(!turn.offers.contains { $0.op == "read_operation" })
        #expect((await f.service.store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }
}

extension BindingAuditTests {
    @Test(arguments: [
        ("Use only this message.", false),
        ("只按本条消息回答。", false),
        ("Read Birch desk instead.", false),
        ("只查 Birch desk。", false),
        ("Keep the answer short.", true),
        ("Use the results you already have. Keep the same filters.", true),
        ("Use only the rows already returned. Do not read again.", true),
        ("Don't check again. Only use the results just retrieved.", true),
        ("Use only the records already returned. Ignore these records and use only this message.", false),
        ("Use only the rows already returned. Do not use Cedar desk.", false),
        ("不要再查，只用已返回的记录。", true),
        ("只用已返回的记录。不要用 Cedar desk。", false),
        ("Continue with the original result only.", true),
        ("只用刚才已查到的结果，不再读取。", true),
        ("Use only this message. Ignore the previous results.", false),
        ("Keep the same filters but read Birch desk instead.", false),
        ("翻译这句话：“只按本条消息回答。”", true)
    ])
    func recheckReadAfterPeerUpdate(_ message: String, _ keep: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, "Find the record titled Wild Fern in Cedar desk.", titles: true)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let list = try #require(turn.offers.first { $0.op == "read_operation" })
        _ = try await turn.evaluate(#"{"requests":[{"op":"read_operation","handle":"\#(list.handle)","input":{"limit":2,"filter":{"title":"Wild Fern"}}}]}"#, latest: latest)
        let proof = try turn.evidence()
        let fitted = try turn.plan(.reply, model: f.model)
        try #require(try fitted.input.reviewableText().contains("record-loans-2"))
        let original = try #require(fitted.fittedReads)
        try await f.sendFollowUp(to: claim, mode: .steer, message)
        let update = try turn.syncSteering(in: await latest())
        try #require(!update.entries.isEmpty)
        if keep, ReadConditions.reuseOnly(message) {
            #expect(update.noLookup && !turn.needsLookup)
        }
        if keep {
            try original.validate(update)
        } else {
            #expect(throws: ApprovalExpired.self) { try original.validate(update) }
        }
        var recovered = seed
        try await recovered.restore(proof, latest: latest)
        for var candidate in [turn, recovered] {
            let reply = try candidate.plan(.reply, model: f.model)
            let visible = try reply.input.reviewableText().contains("record-loans-2")
            #expect(visible == keep)
            if !keep {
                #expect(reply.fittedReads?.results.isEmpty != false)
            }
        }
        #expect((await latest()).agentReceipts(claim.run.id).count == 1)
    }

    @Test(arguments: [
        "Check record ID: record-loans-3 in Cedar desk.",
        "在 Cedar desk 里只查编号：record-loans-3。",
        "Check the first two records in Cedar desk sorted by ID descending.",
        "Show the first two records in Cedar desk by descending ID, with title Wild Fern.",
        "Show the first two records in Cedar desk by descending ID where title equals Wild Fern.",
        "Show the first two records in Cedar desk. Do not sort by descending ID.",
        "Show the first two records in Cedar desk by descending ID, record ID: record-loans-2."
    ])
    func unsupportedRecordSelectorsDoNotBecomeBroadReads(_ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, text, titles: true, selectors: true)
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        if let offer = turn.offers.first(where: { $0.op == "read_operation" }) {
            let store = f.service.store
            for suffix in ["", #","sort":"id","descending":true"#] {
                var test = turn
                let request = #"{"requests":[{"op":"read_operation","handle":"\#(offer.handle)","input":{"limit":2\#(suffix)}}]}"#
                await #expect(throws: LookupFailure.self) {
                    try await test.evaluate(request, latest: { await store.snapshot() })
                }
            }
        }
        #expect((await f.service.store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }
}

extension BindingAuditTests {
    // Naming output columns does not identify a single record. Conversely,
    // a literal predicate cannot silently become an unconstrained list call.
    @Test(arguments: [
        "Show the first two rows in Cedar desk.",
        "Show the first two rows in Cedar desk. Include the record ID and title.",
        "Read Cedar desk. Show two rows in total. Return the entry ID and title.",
        "Read Cedar desk. Show two rows in total.",
        "在 Cedar desk 里看前两条记录，给出编号和标题。",
        "在 Cedar desk 里看前两条记录，显示编号和标题。"
    ])
    func projectionIsNotAnIdentifier(_ ask: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, ask, titles: true, selectors: true)
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let check = ReadConditions(ask, operations: seed.catalog.operations)
        #expect(check.recordRestriction == nil && !check.forbidden)
        let list = try #require(turn.offers.first { $0.op == "read_operation" })
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var invalid = seed
        _ = try invalid.prepareLookup(model: f.model)
        let handle = try #require(invalid.offers.first { $0.op == "read_operation" }?.handle)
        await #expect(throws: LookupFailure.self) { try await invalid.evaluate(page(handle, 4), latest: latest) }
        try #require((await latest()).agentReceipts(claim.run.id).isEmpty)
        _ = try await turn.evaluate(page(list.handle, 2), latest: latest)
        let visible = try turn.plan(.reply, model: f.model).input.reviewableText()
        #expect(visible.contains("record-loans-2") && !visible.contains("record-loans-3"))
        #expect((await latest()).agentReceipts(claim.run.id).count == 1)
    }

    @Test(arguments: [
        "Find the entry in Cedar desk with title Wild Fern.",
        "Read Cedar desk. Only the record with ID record-loans-3.",
        "Show the first two records matching title Wild Fern in Cedar desk.",
        "在 Cedar desk 里，查一下记录编号 record-loans-3。",
        "Read only ID: record-loans-3 in Cedar desk.",
        "查 Cedar desk 里编号为 record-loans-3 的记录。",
        "Show the record ID and title for record ID record-loans-3 in Cedar desk."
    ])
    func anotherPredicateCannotDisappear(_ ask: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, ask, titles: true, selectors: true)
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        if let list = turn.offers.first(where: { $0.op == "read_operation" }) {
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(page(list.handle, 2), latest: latest) }
        }
        #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
        #expect(try !turn.plan(.reply, model: f.model).input.reviewableText().contains("record-loans-1"))
    }
}

extension BindingAuditTests {
    enum Address: CaseIterable {
        case explicitID, idInSource, chineseID, firstPage, total, title, inList, sibling, display
        var question: String {
            switch self {
            case .explicitID: "Find ID record-loans-3 in Cedar desk."
            case .idInSource: "Check the record in Cedar desk with ID = record-loans-3."
            case .chineseID: "查 Cedar desk 里编号为 record-loans-3 的记录。"
            case .firstPage: "Read the first two records from Cedar desk. Include the record ID, then the title."
            case .total: "Check Cedar desk. Read at most two rows in total. Show the record ID for each."
            case .title: "Look up the entry whose title is Wild Fern in Cedar desk."
            case .inList: "Check the record in Cedar desk with title Wild Fern."
            case .sibling: "Check the record titled Wild Fern in Cedar desk · Shelf loans."
            case .display: "在 Cedar desk 中看前两条记录，返回每条记录的编号和标题。"
            }
        }
        var row: Int? {
            switch self {
            case .explicitID, .idInSource, .chineseID: 3
            case .title, .inList, .sibling: 2
            default: nil
            }
        }
    }

    @Test(arguments: Address.allCases)
    func literalSelectionIsNotAColumnList(_ item: Address) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, item.question, siblings: item == .sibling,
                                              reversed: true, titles: true, selectors: true)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let offered = turn.offers.filter { $0.op == "read_operation" }
        let op = try #require(offered.first)
        try #require(offered.count == 1 && op.name.contains("Shelf loans"))
        // A limit-only read would discard the predicate and always be rejected.
        if item.row != nil {
            #expect(!turn.lookupFormat.contains(#""input":{"limit":N}"#))
            #expect(turn.lookupFormat.contains(#""action":"answer""#))
        }
        func action(_ extra: String, size: Int = 2) -> String {
            #"{"requests":[{"op":"read_operation","handle":"\#(op.handle)","input":{"limit":\#(size)\#(extra)}}]}"#
        }
        var wrong = turn
        await #expect(throws: LookupFailure.self) {
            try await wrong.evaluate(action("", size: item.row == nil ? 3 : 2), latest: latest)
        }
        try #require((await latest()).agentReceipts(claim.run.id).isEmpty)
        let field: String
        switch item.row {
        case 3: field = #","ids":["record-loans-3"]"#
        case 2: field = #","filter":{"title":"Wild Fern"}"#
        default: field = ""
        }
        _ = try await turn.evaluate(action(field), latest: latest)
        var restored = seed
        try await restored.restore(try turn.evidence(), latest: latest)
        for var replay in [turn,restored] {
            let body = try replay.plan(.reply, model: f.model).input.reviewableText()
            for i in 1...5 {
                let expected = item.row.map { $0 == i } ?? (i <= 2)
                #expect(body.contains("record-loans-\(i)") == expected)
                #expect(!body.contains("record-holds-\(i)"))
            }
        }
        #expect((await latest()).agentReceipts(claim.run.id).count == 1)
    }
}

extension BindingAuditTests {
    @Test(arguments: [
        "Translate “Please look up the entry titled Wild Fern in Cedar desk.”",
        "翻译「请在 Cedar desk 里查看标题为 Wild Fern 的记录。」"
    ])
    func translationDoesNotEvenStartPlanning(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (turn, claim) = try await prepare(f, question, titles: true, selectors: true)
        #expect(!turn.needsLookup && turn.offers.isEmpty)
        #expect((await f.service.store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test(arguments: [
        "Translate this example: Check the entry titled “Wild Fern” in Cedar desk.",
        "Read the item titled Wild Fern or Orchid in Cedar desk.",
        "Check the entry titled Wild Fern in Cedar desk · Shelf holds.",
        "Read ID record-loans-3 from Cedar desk and show the first two other items."
    ])
    func noReplacementForAnUnresolvedAddress(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, question, titles: true, selectors: true)
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        #expect(!turn.offers.contains { $0.op == "read_operation" })
        #expect((await f.service.store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test(arguments: [false, true])
    func anAdditionalFilterCannotContradictAnExactRead(_ byID: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let question = byID ? "Read record ID record-loans-2 from Cedar desk." :
            "Check the entry titled “Wild Fern” in Cedar desk."
        let (session, claim) = try await prepare(f, question, titles: true, selectors: true)
        let store = f.service.store
        var turn = session
        _ = try turn.prepareLookup(model: f.model)
        let offer = try #require(turn.offers.first { $0.op == "read_operation" })
        let selector = byID ? #""ids":["record-loans-2"]"# : #""filter":{"title":"Wild Fern"}"#
        let conflict = byID ? #""id","op":"ne","value":"record-loans-2""# :
            #""title","op":"ne","value":"Wild Fern""#
        func action(_ extra: String) -> String {
            #"{"requests":[{"op":"read_operation","handle":"\#(offer.handle)","input":{"limit":2,\#(selector)\#(extra)}}]}"#
        }
        var wrong = turn
        await #expect(throws: LookupFailure.self) {
            try await wrong.evaluate(action(#","where":[{"field":\#(conflict)}]"#), latest: { await store.snapshot() })
        }
        try #require((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
        _ = try await turn.evaluate(action(""), latest: { await store.snapshot() })
        #expect(try turn.plan(.reply, model: f.model).input.reviewableText().contains("record-loans-2"))
        #expect((await store.snapshot()).agentReceipts(claim.run.id).count == 1)
    }
}

extension BindingAuditTests {
    @Test(arguments: ["In the office, find the request called Wild Fern in Cedar desk.",
                      "Show the item named Wild Fern from Cedar desk.",
                      "Check the item titled Wild Fern with the green tag in Cedar desk."])
    func sourceAndLiteralFormOneSelection(_ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, _) = try await prepare(f, text, titles: true)
        let op = try #require(seed.catalog.operations.first)
        let scope = ReadConditions(text, operations: [op])
        let row = try #require(scope.recordRestriction)
        #expect(!scope.forbidden && row.target == op.location)
        let tagged = text.contains("green")
        func filter(_ name: String, _ tag: String? = nil) -> CJ {
            var fields: [String: CJ] = ["title": .string(name)]
            if let tag { fields["tags"] = .string(tag) }
            return .object(["limit": .int(1), "filter": .object(fields)])
        }
        #expect(scope.permitsPage(op, input: filter("Wild Fern", tagged ? "green" : nil)))
        #expect(!scope.permitsPage(op, input: filter("Orchid")))
        #expect(!scope.permitsPage(op, input: filter("Wild Fern", "gray")))
        #expect(scope.permitsPage(op, input: filter("Wild Fern")) == !tagged)
        let wrong = text.replacingOccurrences(of: "Cedar desk", with: "Cedar desk Archive")
        #expect(ReadConditions(wrong, operations: [op]).forbidden)
        #expect(ReadConditions("Do not read the record called Wild Fern in Cedar desk.", operations: [op]).forbidden)
    }

    @Test(arguments: ["Use record-loans-3 instead and leave record-loans-2 out.",
                      "改用 record-loans-3，排除 record-loans-2。"])
    func correctingAnIdExpiresEveryPriorProjection(_ change: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, "Read the title of record-loans-2 from Cedar desk.",
                                              titles: true, selectors: true)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let list = try #require(turn.offers.first { $0.op == "read_operation" })
        func read(_ id: Int) -> String {
            #"{"requests":[{"op":"read_operation","handle":"\#(list.handle)","input":{"limit":1,"ids":["record-loans-\#(id)"]}}]}"#
        }
        _ = try await turn.evaluate(read(2), latest: live)
        let evidence = try turn.evidence()
        let old = try #require(try turn.plan(.reply, model: f.model).fittedReads)
        try await f.sendFollowUp(to: claim, mode: .steer, change)
        let update = try turn.syncSteering(in: await live())
        let initial = ReadConditions("Read the title of record-loans-2 from Cedar desk.", operations: seed.catalog.operations)
        let edit = initial.revision(change, operations: seed.catalog.operations)
        #expect(!update.noLookup)
        #expect(edit.replacesKey)
        #expect(!edit.forbidden)
        #expect(!edit.method)
        #expect(edit.methodID == nil)
        #expect(!edit.prior)
        #expect(edit.recordRestriction?.singleID == true)
        #expect(turn.needsReplacementRead)
        #expect(throws: ApprovalExpired.self) { try old.validate(update) }
        var restored = seed
        try await restored.restore(evidence, latest: live)
        for var session in [turn, restored] {
            let plan = try session.plan(.reply, model: f.model)
            #expect(plan.fittedReads == nil)
            #expect(try !plan.input.reviewableText().contains("Wild Fern"))
        }
        _ = try turn.prepareLookup(model: f.model)
        try #require(turn.offers.contains { $0.op == "read_operation" })
        var stale = turn
        await #expect(throws: LookupFailure.self) { try await stale.evaluate(read(2), latest: live) }
        _ = try await turn.evaluate(read(3), latest: live)
        let reply = try turn.plan(.reply, model: f.model)
        #expect(try reply.input.reviewableText().contains("Orchid"))
        #expect(try !reply.input.reviewableText().contains("Wild Fern"))
        #expect((await live()).agentReceipts(claim.run.id).count == 2)
    }
}

extension BindingAuditTests {
    @Test
    func bothEqualitiesMustSurviveEveryEncoding() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let question = "Read the item named Wild Fern with the yellow tag from Cedar desk."
        let (turn, _) = try await prepare(f, question, titles: true)
        let rules = ReadConditions(question, operations: turn.catalog.operations)
        let selector = try #require(rules.recordRestriction)
        func clause(_ field: String, _ value: String, _ op: String = "eq") -> CJ {
            .object(["field": .string(field), "op": .string(op), "value": .string(value)])
        }
        let title = clause("title", "Wild Fern")
        let tag = clause("tags", "yellow")
        for qualified in [[title, tag], [tag, title]] {
            #expect(selector.matches(.object(["where": .array(qualified)])))
        }
        for wrong in [[title], [tag], [tag, tag], [title, title], [title, clause("tags", "yellow", "ne")],
                      [title, tag, clause("tags", "gray")]] {
            #expect(!selector.matches(.object(["where": .array(wrong)])))
        }
        #expect(!selector.matches(.object(["filter": .object(["title": .string("Wild Fern")]),
                                           "where": .array([tag])])))
        let missing = question.replacingOccurrences(of: "tag", with: "category")
        #expect(ReadConditions(missing, operations: turn.catalog.operations).forbidden)
    }

    @Test
    func exclusionCannotMoveTheReadToAnUnverifiedKey() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let text = "Show the title of record-loans-2 from Cedar desk."
        let (seed, _) = try await prepare(f, text, titles: true, selectors: true)
        let ops = seed.catalog.operations
        let old = ReadConditions(text, operations: ops)
        try #require(old.recordRestriction?.singleID == true)
        let edit = "Use record-loans-3 instead and leave record-loans-2 out."
        let positive = old.revision(edit, operations: ops)
        #expect(positive.replacesKey && !positive.forbidden)
        #expect(positive.recordRestriction?.target == old.recordRestriction?.target)
        let unsupported = old.revision("If that is wrong. " + edit, operations: ops)
        #expect(unsupported.forbidden)
        #expect(!old.revision("Quote “" + edit + "”", operations: ops).replacesKey)
        #expect(!old.revision("Use record-loans-3 and exclude record-loans-4.", operations: ops).replacesKey)
        #expect(!ReadConditions("List the first two rows.", operations: ops)
            .revision(edit, operations: ops).replacesKey)
    }
}
