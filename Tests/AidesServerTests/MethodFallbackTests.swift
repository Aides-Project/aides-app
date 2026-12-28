import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    enum GuideFallback: CaseIterable, Sendable { case named, voluntary, alternate, both, initial, revoked, plainRows, layout }

    @Test(arguments: GuideFallback.allCases)
    func malformedAfterMethod(_ mode: GuideFallback) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(1, enabled: 1, perPackage: 1, on: f,
                          guidance: "Main rule G-91.", paged: true, supplement: "Required appendix T-62.")
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let ask: String
        switch mode {
        case .named, .revoked: ask = "Use the Reading guide. Inspect Catalog 0."
        case .alternate: ask = "Use the Backup guide. Inspect Catalog 0."
        case .both: ask = "Review the sample with both procedures. Inspect Catalog 0."
        case .plainRows: ask = "Inspect six rows of Catalog 0."
        case .layout: ask = "Inspect six rows of Catalog 0. Format the answer in two rows."
        case .voluntary, .initial: ask = "Review the sample. Inspect Catalog 0."
        }
        // Its description overlaps the task, but is not a direction to
        // consult it. Only the body carries the independent marker.
        try await store.update { state in
            let area = try #require(state.bindings?.first { $0.kind == .skill }?.area)
            let manifest = """
            {"id":"auxiliary","name":"Other guides","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0",
             "skills":[{"id":"backup","entry":"skills/backup/SKILL.md"}]}
            """
            let guide = "---\nname: Backup guide\ndescription: Review the sample. Inspect Catalog 0. Use the Reading guide.\n---\nIndependent rule Z-82."
            let files = ["component.json": Data(manifest.utf8), "skills/backup/SKILL.md": Data(guide.utf8)]
            try chat.registry.install(LocalImport(source: "auxiliary", files: files), state: &state)
            let item = try #require(state.installed?.values.first { $0.manifest.id == "auxiliary" })
            state.components.areaMembers?[area, default: []].append(item.storageKey)
            try state.bind(.init(area: area, component: item.storageKey, kind: .skill, entry: "backup"))
            state.revise()
        }
        let claim = try await chat.submit(ask, peer: true)
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        if mode == .plainRows || mode == .layout {
            guard case .request = try turn.prepareLookup(model: f.model) else {
                Issue.record("Expected a genuine list proposal")
                return
            }
            await #expect(throws: LookupFailure.self) { try await turn.evaluate("{", latest: latest) }
            turn.planningIncomplete = true
            try await turn.fallback(latest: latest)
            let attempts = try turn.evidence().checked(for: pin).operations
            #expect(!attempts.contains { $0.operation == .load_skill })
            #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
            return
        }
        let primary = try #require(turn.catalog.skills.first { $0.entry.id == "guide" })
        let backup = try #require(turn.catalog.skills.first { $0.entry.id == "backup" })
        var loop = AgentLoop()
        let steps: [String] = switch mode {
        case .initial: []
        case .alternate: [backup.handle]
        default: [primary.handle, "appendix"]
        }
        for step in steps {
            guard case .request = try turn.prepareLookup(model: f.model) else {
                Issue.record("The chosen method should be accessible")
                return
            }
            let offer = try #require(turn.offers.first { step == "appendix" ? $0.op == "read_resource" : $0.handle == step })
            let input = #"{"requests":[{"op":"\#(offer.op)","handle":"\#(offer.handle)"}]}"#
            let observation = try await turn.evaluate(input, latest: latest)
            _ = loop.observe(observation)
        }
        guard case .lookup = loop.next(eligible: turn.needsLookup, consumed: turn.calls, reads: turn.reads,
                                      now: .now, deadline: turn.deadline),
              case .request(let next) = try turn.prepareLookup(model: f.model) else {
            Issue.record("Expected a genuine remaining planning opportunity")
            return
        }
        if steps.count == 2 {
            let prompt = try next.input.reviewableText()
            try #require(prompt.contains("G-91") && prompt.contains("T-62"))
        }
        if mode == .both {
            let other = try #require(turn.offers.first { $0.handle == backup.handle })
            let load = #"{"requests":[{"op":"load_skill","handle":"\#(other.handle)"}]}"#
            _ = try await turn.evaluate(load, latest: latest)
        } else {
            await #expect(throws: LookupFailure.self) { try await turn.evaluate("{", latest: latest) }
            let fallback = loop.beginFallback()
            try #require(fallback)
            turn.planningIncomplete = true
            if mode == .revoked {
                var revoked = await latest()
                revoked.bindings?.removeAll { $0.id == primary.binding.id }
                await #expect(throws: StorageError.self) { try await turn.fallback(latest: fixedState(revoked)) }
                return
            }
            try await turn.fallback(latest: latest)
        }
        let methods = try turn.evidence().checked(for: pin).operations.filter { $0.operation == .load_skill }
        #expect(methods.count == (mode == .both ? 2 : 1))
        #expect(methods.filter(\.automatic).count == (mode == .initial ? 1 : 0))
        #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
        #expect(turn.verifiedCount == 0)
        if mode != .initial {
            let reply = try turn.plan(.reply, model: f.model).input.reviewableText()
            #expect(reply.contains("Z-82") == (mode == .alternate || mode == .both))
            #expect(reply.contains("T-62") == (mode != .alternate))
        }
    }
}
