import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    enum SiblingPage: CaseIterable, Sendable { case arrivals, returns, shortTitle, mixedCounts, wrongCount, partial, unknown }

    // One selected connector, two independent collections. A second connector
    // shares the package, operation IDs and first word of the account label.
    @Test(arguments: SiblingPage.allCases)
    func requestedSiblingPage(_ mode: SiblingPage) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let area = try #require(f.chat.areaID)
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let selected = try await store.update { state in
            let manifest = """
            {"id":"parcels","name":"Parcel service","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0",
             "connectors":[{"id":"desk","name":"Desk","entry":"connector/desk.json"}]}
            """
            let operations = ["arrivals", "returns"].map { key in
                """
                {"id":"\(key)","name":"Parcel \(key)","description":"List parcel \(key)",
                 "input":{"type":"object","properties":{"limit":{"type":"integer"}},"required":["limit"]},
                 "output":{"type":"object"},"availability":["agent"],"effects":["read"],
                 "execution":{"adapter":"storage","collection":"\(key)","action":"list"}}
                """
            }
            let connector = """
            {"datasets":[{"id":"records","version":1,"collections":[
               {"id":"arrivals","schema":{"type":"object"}},{"id":"returns","schema":{"type":"object"}}]}],
             "operations":[\(operations.joined(separator:","))]}
            """
            let files = ["component.json": Data(manifest.utf8), "connector/desk.json": Data(connector.utf8)]
            try chat.registry.install(LocalImport(source: "desks", files: files), state: &state)
            let pack = try #require(state.installed?.values.first { $0.manifest.id == "parcels" })
            state.components.areaMembers?[area, default: []].append(pack.storageKey)
            var ids = [UUID]()
            for region in ["East", "West"] {
                let binding = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "desk")
                let definition = try #require(pack.definition(binding))
                let schema = try #require(definition["datasets"]?.list.first)
                var data = ComponentDataset(area: area, name: region, definition: schema, manager: pack.installation)
                for key in ["arrivals", "returns"] {
                    data.records[key] = (1...6).map { .object(["id": .string("\(region)-\(key)-\($0)")]) }
                }
                state.components.datasets[data.id] = data
                try state.bind(binding)
                ids.append(binding.id)
                state.components.settings[binding.id] = .object([
                    "name": .string("Harbor " + region), "dataset": .id(data.id),
                    "operations": .array([.string("arrivals"), .string("returns")])
                ])
            }
            state.revise()
            return ids[0]
        }
        let original = await latest()
        var selection = TurnSelection(revision: original.contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.lookup = true
        selection.approved = [selected]
        let target = mode == .returns ? "returns" : "arrivals"
        let display = "Harbor East · Parcel " + target
        let initial = mode == .shortTitle ? "Parcel " + target : display
        var ask = "Read the first two rows of \(initial)."
        if mode == .unknown { ask = "Read the first two rows of Harbor East · Parcel disputes." }
        let multiple = [SiblingPage.mixedCounts, .wrongCount, .partial].contains(mode)
        if multiple { ask += " Read the first five rows of Harbor East · Parcel returns." }
        let claim = try await chat.submit(ask, peer: true, selection: selection)
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        let chosen = turn.catalog.operations.filter { $0.binding.id == selected && $0.explicit }
        try #require(chosen.count == 2 && chosen.contains { $0.title == display })
        let single = mode == .arrivals || mode == .returns
        guard case .request = try turn.prepareLookup(model: f.model) else {
            print("SIBLING_PAGE mode=\(mode) no_proposal=true")
            if single || multiple { Issue.record("Expected the operation named by its complete menu title") }
            return
        }
        let eligible = turn.offers.filter { $0.op == "read_operation" }
        try #require(single || multiple)
        #expect(eligible.count == (single ? 1 : 2))
        #expect(!eligible.contains { $0.name.hasPrefix("Harbor West ·") })
        let handle = try #require(eligible.first { $0.name.hasPrefix(display + " [") }?.handle)
        func page(_ handle: String, _ limit: Int) -> String {
            #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":\#(limit)}}]}"#
        }
        // Excerpt receipts intentionally retain an action key rather than
        // the raw operation and input. Validate its target and limit together.
        func expectedKey(_ id: String, _ limit: Int) throws -> String {
            let action = try #require(chosen.first { $0.id == id })
            let read = Lookup(op: .read_operation, handle: nil, query: nil, filter: nil,
                              input: .object(["limit": .int(limit)]))
            return try VerifiedEvidence.Read.key(read, target: action.location)
        }
        if mode == .wrongCount {
            do {
                _ = try await turn.evaluate(page(handle, 5), latest: latest)
                Issue.record("A larger count on the other operation cannot raise this limit")
            } catch is LookupFailure {}
            #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
            return
        }
        let observed = try await turn.evaluate(page(handle, 2), latest: latest)
        let rows = (await latest()).agentReceipts(claim.run.id).map(\.1)
        let firstKey = try expectedKey(target, 2)
        try #require(rows.count == 1 && rows.first?["binding"]?.uuid == selected)
        try #require(rows.first?["status"] == .string("excerpt") && rows.first?["actionKey"]?.text == firstKey)
        let reply = try turn.plan(.reply, model: f.model)
        let wire = try reply.input.reviewableText()
        #expect(wire.contains("East-\(target)-2") && !wire.contains("East-\(target)-3") && !wire.contains("West-"))
        print("SIBLING_PAGE mode=\(mode) offers=\(eligible.count) pending=\(turn.pendingPage) missing=\(observed.missing) coverage=\(reply.coverage.missing)")
        if single {
            #expect(!turn.pendingPage && observed.missing == 0)
            #expect(reply.coverage.missing == 0 && !wire.contains("Lookup incomplete."))
        } else if multiple {
            #expect(turn.pendingPage && observed.missing > 0)
            guard case .request = try turn.prepareLookup(model: f.model),
                  let second = turn.offers.first(where: { $0.name.hasPrefix("Harbor East · Parcel returns [") }) else {
                Issue.record("The second list is still outstanding")
                return
            }
            do {
                let size = mode == .partial ? 2 : 5
                let next = try await turn.evaluate(page(second.handle, size), latest: latest)
                let secondRows = (await latest()).agentReceipts(claim.run.id).map(\.1)
                let secondKey = try expectedKey("returns", size)
                #expect(secondRows.count == 2 && secondRows.allSatisfy { $0["binding"]?.uuid == selected })
                #expect(Set(secondRows.compactMap { $0["actionKey"]?.text }) == [firstKey, secondKey])
                let sent = try turn.plan(.reply, model: f.model).input.reviewableText()
                #expect(sent.contains("East-returns-2") && !sent.contains("East-returns-6"))
                #expect(sent.contains("East-returns-5") == (size == 5))
                #expect(turn.pendingPage == (size < 5))
                #expect((next.missing > 0) == (size < 5))
                print("SIBLING_PAGE mixed_second=permitted missing=\(next.missing)")
            } catch is LookupFailure {
                #expect((await latest()).agentReceipts(claim.run.id).count == 1)
                Issue.record("A separate explicit limit was blocked")
            }
        }
    }
}
