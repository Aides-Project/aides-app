import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    enum PagePair: CaseIterable, Sendable {
        case identicalRequest, equalResults, distinctResults, separateBindings, narrowWindow
    }

    @Test(arguments: PagePair.allCases)
    func fittedOperationCoverage(_ pair: PagePair) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let accounts = pair == .separateBindings ? 2 : 1
        let different = pair == .distinctResults || pair == .narrowWindow
        try await install(accounts, enabled: accounts, perPackage: 1, on: f, paged: true, titled:true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        try await store.update { state in
            for id in Array(state.components.datasets.keys) {
                let second: CJ = pair == .narrowWindow
                    ? .object(["id": .string("entry-F35"), "title": .string(String(repeating: "sample ", count: 900))])
                    : .object(["id": .string("entry-F35"),"title": .string("second")])
                state.components.datasets[id]?.records["rows"] = [.object(["id": .string("entry-G42"),"title": .string("first")]), second]
            }
            state.revise()
        }
        let claim = try await chat.submit("Check the catalog and compare the results.", peer: true, selection:selected(f))
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        // A collection with two rows returns the same bytes for limits 2 and 3.
        // A repeated request must still produce only one effect and citation.
        for index in 0..<2 {
            _ = try turn.plan(.lookup, model: f.model)
            let title = "Catalog \(accounts == 2 ? index : 0) ·"
            let handle = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.hasPrefix(title) }?.handle)
            let size = index == 0 ? 2 : pair == .equalResults ? 3 : different ? 1 : 2
            let cmd = #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":\#(size)}}]}"#
            let facts = try await turn.evaluate(cmd, latest: latest)
            #expect(facts.duplicateOnly == (index == 1 && pair == .identicalRequest))
            #expect(facts.gained == !facts.duplicateOnly)
        }
        let expected = pair == .identicalRequest ? 1 : 2
        let proof = try turn.evidence()
        let reads = try proof.checked(for: pin).operations.filter { $0.operation == .read_operation }
        let keys = Set(reads.map(\.fingerprint))
        #expect(keys.count == expected && turn.reads == expected)
        let live = await latest()
        let rows = live.agentReceipts(claim.run.id).map(\.1)
        #expect(rows.count == expected && Set(rows.compactMap { $0["actionKey"]?.text }) == keys)
        let results = rows.compactMap { $0["preview"]?.text }
        #expect(Set(results).count == (different ? 2 : 1))
        var plan = try turn.plan(.reply, model: f.model)
        func sources(_ plan: ContextPlan) -> [String] {
            plan.trace.sources.filter { $0.location.position.hasPrefix("operation/") }.map(\.id)
        }
        let citations = Set(sources(plan))
        let sent = plan.input.blocks.filter { citations.contains($0.citation) }
        #expect(citations.count == expected)
        #expect(sent.map(\.text).sorted() == results.sorted())
        #expect(plan.coverage.verified == expected && plan.coverage.missing == 0)
        let wire = try plan.input.reviewableText()
        #expect(!keys.contains { wire.contains($0) })
        #expect(!wire.contains("entry-G42") && !wire.contains("entry-F35"))
        try plan.dependencies.validate(pin, state: live, registry: chat.registry)

        // Restoration uses both original receipts, never a replacement read.
        var resumed = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
        try await resumed.restore(proof, latest: latest)
        let recovered = try resumed.plan(.reply, model: f.model)
        #expect(sources(recovered) == sources(plan))
        #expect(recovered.input.blocks.filter { citations.contains($0.citation) }.map(\.text).sorted() == results.sorted())
        #expect((await latest()).agentReceipts(claim.run.id).count == expected)
        var stale = live
        for id in Array(stale.components.datasets.keys) { stale.components.datasets[id]?.revision += 1 }
        #expect(throws: (any Error).self) { try recovered.dependencies.validate(pin, state: stale, registry: chat.registry) }

        if pair == .separateBindings {
            // Equal bytes from two accounts do not make their grants interchangeable.
            let originals = plan.trace.sources.filter { citations.contains($0.id) }
            let target = try #require(originals.first)
            let other = try #require(originals.last)
            #expect(target.location.id != other.location.id)
            var changed = live
            let binding = try #require(changed.bindings?.firstIndex { $0.id == target.location.id })
            let gateway = OperationGateway(registry: chat.registry)
            var published = live
            published.context.traces[claim.run.id] = plan.trace
            let run = try #require(published.runs.firstIndex { $0.id == claim.run.id })
            published.runs[run].status = .completed
            // Resolve both links through the same reader used when opening
            // an actual citation. Matching digests cannot identify an account.
            var destinations = [String: String]()
            for index in 0..<2 {
                let package = try #require(live.installed?.values.first { $0.manifest.id == "synthetic\(index)" })
                let account = try #require(live.bindings?.first { $0.component == package.storageKey })
                let source = try #require(originals.first { $0.location.id == account.id })
                #expect(source.location.position.hasPrefix("operation/read000\(index)/"))
                let opened = try gateway.citation(claim.run.id, key: source.id, device: pin.deviceID, in: published)
                #expect(opened.hasPrefix("Catalog \(index) ·"))
                #expect(opened.hasSuffix("SHA-256 " + LocalImport.digest(Data(results[0].utf8))))
                destinations[source.id] = opened
            }
            #expect(Set(destinations.values).count == 2)
            for enabled in [false, true] {
                changed.bindings?[binding].enabled = enabled
                changed.bindings?[binding].generation = UUID()
                changed.revise()
                #expect(throws: (any Error).self) {
                    try recovered.dependencies.validate(pin, state: changed, registry: chat.registry)
                }
                let current = fixedState(changed)
                await #expect(throws: (any Error).self) {
                    var retry = try await TurnSession(pin, latest: current, work: claim.run, model: f.model,
                        registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
                    try await retry.restore(proof, latest: current)
                }
                var finished = changed
                finished.context.traces[claim.run.id] = plan.trace
                let run = try #require(finished.runs.firstIndex { $0.id == claim.run.id })
                finished.runs[run].status = .completed
                let trace = try gateway.trace(claim.run.id, device: pin.deviceID, in: finished)
                #expect(Set(trace.sources.map(\.id)).intersection(citations) == [other.id])
                #expect(throws: (any Error).self) {
                    _ = try gateway.citation(claim.run.id, key: target.id, device: pin.deviceID, in: finished)
                }
                let text = try gateway.citation(claim.run.id, key: other.id, device: pin.deviceID, in: finished)
                #expect(text == destinations[other.id])
            }
            #expect((await latest()).agentReceipts(claim.run.id).count == expected)
        }

        if pair == .narrowWindow {
            var narrow = f.model
            narrow.contextLength = 4096
            let fitted = try turn.plan(.reply, model: narrow)
            #expect(sources(fitted).count == 1)
            #expect(fitted.coverage.verified == 1 && fitted.coverage.missing == 1)
            // The smaller page must survive intact. Row IDs are host-only,
            // so identify it by its projected cells and its exact receipt.
            let source = try #require(fitted.trace.sources.first { $0.location.position.hasPrefix("operation/") })
            let block = try #require(fitted.input.blocks.first { $0.citation == source.id })
            let page = try JSONDecoder().decode(CJ.self, from: Data(block.text.utf8))
            #expect(page["items"] == .array([.object(["title": .string("first")])]))
            #expect(page["total"] == .int(2) && page["partial"] == .bool(true))
            #expect(page["applied"] == .object(["filtered": .bool(false), "offset": .int(0), "limit": .int(1)]))
            let firstPage = try reads.first { try $0.isFirstPage(limit: 1) }
            let read = try #require(firstPage)
            #expect(read.points == [VerifiedEvidence.Point(source.location, block.text)])
            let narrowWire = try fitted.input.reviewableText()
            #expect(!narrowWire.contains("entry-G42") && !narrowWire.contains("entry-F35"))
            #expect(!narrowWire.contains(String(repeating: "sample ", count: 16)))
        }
        if pair == .equalResults {
            // Both citations can reopen the same title and digest, but
            // neither receipt can be substituted for the other at restore.
            var finished = live
            finished.context.traces[claim.run.id] = plan.trace
            let index = try #require(finished.runs.firstIndex { $0.id == claim.run.id })
            finished.runs[index].status = .completed
            let gateway = OperationGateway(registry: chat.registry)
            let reopened = try citations.map {
                try gateway.citation(claim.run.id, key: $0, device: pin.deviceID, in: finished)
            }
            #expect(Set(reopened).count == 1 && reopened.first?.contains("SHA-256 ") == true)
            var incomplete = live
            let receipt = try #require(incomplete.agentReceipts(claim.run.id).first)
            incomplete.components.receipts[receipt.0] = nil
            let missing = fixedState(incomplete)
            var blocked = try await TurnSession(pin, latest: missing, work: claim.run, model: f.model,
                registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
            await #expect(throws: (any Error).self) { try await blocked.restore(proof, latest: missing) }
        }

        // Exercise the same retry as a narrower template, first retaining
        // exactly one result, then none. The issuer alone proves no coverage.
        for kept in (0..<expected).reversed() {
            while sources(plan).count > kept { try #require(try plan.trimOptional()) }
            #expect(sources(plan).count == kept)
            #expect(plan.coverage.verified == kept)
            #expect(plan.coverage.missing == expected - kept)
        }
    }
}
