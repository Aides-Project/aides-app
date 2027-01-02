#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

@Suite(.serialized)
struct CompositeReadTests {
    private struct Menu {
        let first: String
        let last: String

        init(_ turn: TurnSession) throws {
            func handle(_ name: String) throws -> String {
                let op = try #require(turn.catalog.operations.first { $0.component == name + " Index" })
                return try #require(turn.offers.first { $0.handle.hasPrefix(op.handle + "-") }?.handle)
            }
            first = try handle("Harbor")
            last = try handle("Studio")
        }

        func proposal(_ firstInput: String = #"{"limit":2}"#, _ lastInput: String = #"{"limit":10}"#,
                      link: String = "title", recheck: Bool = false) -> String {
            let again = recheck ? #","recheck":true"# : ""
            return #"{"compose":[{"handle":"\#(first)","input":\#(firstInput),"column":"\#(link)"},{"handle":"\#(last)","input":\#(lastInput),"match":"\#(link)","column":"note"}]\#(again)}"#
        }
    }

    @Test(arguments: [false, true])
    func distinctKeysCrossPageRecoveryAndRevocation(_ later: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let (seed, claim) = try await RecordBindingTests().prepare(f, "Compare both.", ordinary: true,
                                                                   extraRows: later ? 100 : 0)
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let menu = try Menu(turn)
        let code = menu.proposal(later ? #"{"offset":100,"limit":2}"# : #"{"limit":2}"#)
        let facts = try await turn.evaluateComposite(code, latest: live, delivered: true)
        try #require(facts?.verified == 2)
        #expect(turn.reads == 3)
        #expect(turn.pendingPage == later)
        let checkpoint = try turn.evidence()
        let record = try checkpoint.checked(for: turn.request)
        let chain = record.operations.filter { $0.operation == .read_operation }
        try #require(chain.count == 3)
        #expect(chain[0].target?.id != chain[1].target?.id)
        #expect(chain[1].target == chain[2].target)
        let firstTarget = try #require(chain[0].target)
        #expect(chain[1].compositeOrigins == [firstTarget])
        let payload = String(decoding: try AppJSON.encoder().encode(checkpoint), as: UTF8.self)
        let banned = ["Q17","Q74","East","North","Row 101","Row 102","Harbor-new","Harbor-old","Private99"]
        for marker in banned { #expect(!payload.contains(marker)) }
        let receipts = await live().agentReceipts(claim.run.id)
        try #require(receipts.count == 3)
        for (_, receipt) in receipts {
            let preview = try #require(receipt["preview"]?.stringValue)
            #expect(receipt["previewRevision"] != nil && receipt["previewDataset"] != nil)
            for marker in banned { #expect(!preview.contains(marker)) }
            let projected = try ComponentJSONDocument.decode(Data(preview.utf8), path: "receipt")
            #expect(projected["intermediate"] == .bool(projected["items"] == nil))
        }
        var restored = seed
        try await restored.restore(checkpoint, latest: live)
        for var session in [turn, restored] {
            let child = try #require(chain[1].points.first?.location)
            #expect(session.compositeDependencies(for: child).count == 1)
            for purpose in [ContextPurpose.lookup, .reply] {
                let plan = try session.plan(purpose, model: f.model)
                let evidence = plan.input.blocks.map(\.text).joined(separator: "\n")
                for marker in banned { #expect(!evidence.contains(marker)) }
                #expect(evidence.contains(later ? "Studio-101" : "Studio-new"))
                #expect(evidence.contains(later ? "Studio-102" : "Studio-old"))
                if later { #expect(evidence.contains("partial")) }
            }
        }
        // A link-column grant is still required, even though no link values
        // were exposed to this or any future model.
        let origin = try #require(chain.first?.target?.id)
        try await store.update { $0.detach([origin]) }
        var denied = seed
        await #expect(throws: (any Error).self) { try await denied.restore(checkpoint, latest: live) }
    }

    @Test func noPrefixOnInvalidProposalAndNoAccidentalReplay() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let (seed, claim) = try await RecordBindingTests().prepare(f, "Compare.", ordinary: true)
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let menu = try Menu(turn)
        let code = menu.proposal()
        var account = try #require(turn.catalog.operations.first)
        account.accountBound = true
        #expect(!CompositeRead.eligible(account))
        let attack = [
            code.replacingOccurrences(of: menu.last, with: "unknown"),
            code.replacingOccurrences(of: #""column":"note""#, with: #""column":"token""#),
            code.replacingOccurrences(of: #""match":"title""#, with: #""match":"id""#),
            code.replacingOccurrences(of: #""match":"title""#, with: #""match":"title","from":2"#),
            code.replacingOccurrences(of: #""match":"title""#, with: #""match":"title","op":"invoke_operation""#),
            code.replacingOccurrences(of: #""match":"title""#, with: #""match":"title","match":"title""#),
            code.replacingOccurrences(of: #""compose":"#, with: #""action":"answer","compose":"#),
            menu.proposal(#"{"limit":1}"#, #"{"filter":{"title":"override"},"limit":2}"#),
            String(code.dropLast()), code + code
        ]
        for item in attack {
            let rejection = try await turn.evaluateComposite(item, latest: live, delivered: true)
            #expect(rejection?.gained == false)
        }
        let hidden = try await turn.evaluateComposite(code, latest: live, delivered: false)
        #expect(hidden?.gained == false)
        #expect(turn.reads == 0 && turn.checked.isEmpty)
        #expect(await live().agentReceipts(claim.run.id).isEmpty)
        let ordinary = try await turn.evaluateComposite(#"{"action":"answer"}"#, latest: live, delivered: true)
        #expect(ordinary == nil)
        let first = try await turn.evaluateComposite(code, latest: live, delivered: true)
        try #require(first?.verified == 2)
        let duplicate = try await turn.evaluateComposite(menu.proposal(#"{"limit":2,"offset":0}"#),
                                                          latest: live, delivered: true)
        #expect(duplicate?.duplicateOnly == true && turn.reads == 3)
        let repeated = try await turn.evaluateComposite(menu.proposal(recheck: true), latest: live, delivered: true)
        #expect(repeated?.gained == true && turn.reads == 6)
        #expect(await live().agentReceipts(claim.run.id).count == 6)
    }

    @Test(arguments: [false, true])
    func changedGrantAndCancellationBetweenPagesPreventDependentReads(_ cancel: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await RecordBindingTests().prepare(f, "Compare.", ordinary: true)
        let store = f.service.store
        let endpoint = try #require(seed.catalog.operations.first { $0.component == "Studio Index" }?.binding.id)
        let dispatched = Mutex(0)
        let returned = Mutex(false)
        let latest: @Sendable () async -> ServerState = {
            if !cancel, returned.withLock({ $0 }) {
                _ = try? await store.update { state in state.detach([endpoint]) }
            }
            return await store.snapshot()
        }
        let run = Task {
            var turn = seed
            _ = try turn.prepareLookup(model: f.model)
            let code = try Menu(turn).proposal()
            return try await ListReadProbe.$observe.withValue({ task, event in
                guard task == claim.run.id else { return }
                switch event {
                case .invoking: dispatched.withLock { $0 += 1 }
                case .returned:
                    returned.withLock { $0 = true }
                    if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                default: break
                }
            }) {
                try await turn.evaluateComposite(code, latest: latest, delivered: true)
            }
        }
        do {
            let outcome = try await run.value
            #expect(!cancel && outcome?.verified == 1)
        } catch {
            #expect(cancel == (error is CancellationError))
        }
        #expect(dispatched.withLock { $0 } == 1 && returned.withLock { $0 })
        let state = await store.snapshot()
        let receipts = state.agentReceipts(claim.run.id)
        #expect(receipts.count == (cancel ? 0 : 1))
        #expect(!receipts.contains { $0.1["binding"]?.uuid == endpoint })
        if !cancel { #expect(state.components.settings[endpoint] == nil) }
    }

    @Test func emptyAndNonUniqueAreNotArbitraryFirstMatches() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let (seed, _) = try await RecordBindingTests().prepare(f, "Compare.", equalHues: true, ordinary: true)
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let menu = try Menu(turn)
        _ = try await turn.evaluateComposite(menu.proposal(#"{"limit":1,"filter":{"title":"Absent"}}"#),
                                             latest: live, delivered: true)
        #expect(turn.reads == 1 && turn.checked.last?.outcome == .noMatch)
        _ = try await turn.evaluateComposite(menu.proposal(link: "hue"), latest: live, delivered: true)
        #expect(turn.reads == 3) // Duplicate key, one destination page, both matches.
        let answer = try turn.plan(.reply, model: f.model).input.blocks.map(\.text).joined()
        #expect(answer.contains("Studio-old") && answer.contains("Studio-new"))
        #expect(!answer.contains("Harbor-old") && !answer.contains("Harbor-new"))
        _ = try await turn.evaluateComposite(menu.proposal(#"{"limit":2}"#, #"{"limit":1,"offset":1}"#, link: "hue"),
                                             latest: live, delivered: true)
        #expect(turn.reads == 5 && !turn.pendingPage) // The same selection was already complete.
    }

    @Test func laterPagesRepairOnlyTheirOwnSelectionAcrossReopen() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let (seed, _) = try await RecordBindingTests().prepare(f, "Compare.", equalHues: true, ordinary: true)
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let menu = try Menu(turn)
        let last = menu.proposal(#"{"limit":2}"#, #"{"offset":1,"limit":1}"#, link: "hue")
        _ = try await turn.evaluateComposite(last, latest: live, delivered: true)
        try #require(turn.pendingPage && turn.missingCount > 0)
        #expect(turn.lookupNotice?.contains("Partial coverage") == true)
        let later = try #require(turn.checked.last?.page)
        #expect(later.start == 1 && later.end == 2 && later.total == 2)
        let empty = menu.proposal(#"{"limit":2}"#, #"{"offset":2,"limit":1}"#, link: "hue")
        var outside = turn
        _ = try await outside.evaluateComposite(empty, latest: live, delivered: true)
        #expect(outside.pendingPage && outside.checked.last?.page == nil)
        var different = turn
        let first = menu.proposal(#"{"limit":2}"#, #"{"limit":1}"#, link: "hue")
        let wrong = first.replacingOccurrences(of: #""column":"note""#, with: #""column":"title""#)
        _ = try await different.evaluateComposite(wrong, latest: live, delivered: true)
        #expect(different.pendingPage && different.checked.last?.page?.group != later.group)
        _ = try await turn.evaluateComposite(first, latest: live, delivered: true)
        #expect(turn.checked.last?.page?.group == later.group)
        #expect(turn.lookupNotice?.contains("Partial coverage") == false)
        let proof = try turn.evidence()
        var restored = seed
        try await restored.restore(proof, latest: live)
        for var session in [turn, restored] {
            #expect(!session.pendingPage && session.missingCount == 0)
            let answer = try session.plan(.reply, model: f.model).input.blocks.map(\.text).joined()
            #expect(answer.contains("Studio-old") && answer.contains("Studio-new"))
            #expect(!answer.contains("Lookup incomplete"))
        }
        let dataset = try #require(seed.catalog.operations.first { $0.component == "Studio Index" }?.storageDataset)
        try await store.update { $0.components.datasets[dataset]?.revision += 1 }
        var stale = seed
        await #expect(throws: (any Error).self) { try await stale.restore(proof, latest: live) }
    }

    @Test func identicalFinalCellsFromDistinctPlansKeepDistinctPointsAndDocuments() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let (seed, _) = try await RecordBindingTests().prepare(f, "Compare.", ordinary: true, longNote: "Studio-new")
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let menu = try Menu(turn)
        for title in ["North", "East"] {
            let proposal = menu.proposal(#"{"limit":1,"filter":{"title":"\#(title)"}}"#)
            _ = try await turn.evaluateComposite(proposal, latest: live, delivered: true)
        }
        let proof = try turn.evidence()
        var restored = seed
        try await restored.restore(proof, latest: live)
        for var session in [turn, restored] {
            let finals = session.checked.filter { $0.composition?.step == 2 }
            try #require(finals.count == 2)
            #expect(finals[0].composition?.join != finals[1].composition?.join)
            #expect(finals[0].points.first?.location != finals[1].points.first?.location)
            let reply = try session.plan(.reply, model: f.model)
            #expect(reply.input.blocks.filter { $0.text.contains("Studio-new") }.count == 2)
            #expect(try session.toolDocumentHandles() == ["g1","g2","g3","g4"])
        }
    }

    @Test func fanInRetainsEveryParentButReadsSharedDestinationOnlyOnce() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let (seed, _) = try await RecordBindingTests().prepare(f, "Compare.", ordinary: true)
        let first = try #require(seed.catalog.operations.first { $0.component == "Harbor Index" }?.storageDataset)
        let second = try #require(seed.catalog.operations.first { $0.component == "Studio Index" }?.storageDataset)
        try await store.update { state in
            func row(_ id: String, _ title: String, _ note: String) -> CJ {
                .object(["id": .string(id), "title": .string(title), "note": .string(note), "hue": .string("blue")])
            }
            state.components.datasets[second]?.records["cards"] = [
                row("a","East","X"), row("b","East","Y"), row("c","North","Y"), row("d","North","Z")
            ]
            state.components.datasets[first]?.records["cards"]?.append(contentsOf: [
                row("x","X","first value"), row("y","Y","shared value"), row("z","Z","third value")
            ])
        }
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let menu = try Menu(turn)
        let base = menu.proposal()
        let proposal = String(base.dropLast(2)) +
            #",{"handle":"\#(menu.first)","input":{"limit":1},"match":"title","column":"note"}]}"#
        _ = try await turn.evaluateComposite(proposal, latest: live, delivered: true)
        try #require(turn.reads == 6)
        let proof = try turn.evidence()
        let sharedIndex = try #require(turn.checked.firstIndex { $0.composition?.parents.count == 2 })
        let trace = try #require(turn.checked[sharedIndex].composition)
        let badParents: [[CompositeRead.Parent]] = [
            [], [trace.parents[0], trace.parents[0]], [.init(branch: 1, offset: 2)], [.init(branch: 3, offset: 0)]
        ]
        for parents in badParents {
            var altered = turn.checked
            altered[sharedIndex].composition = .init(join: trace.join, step: trace.step, branch: trace.branch,
                                                     intermediate: false, parents: parents)
            #expect(throws: CheckpointError.self) {
                try VerifiedEvidence(turn.request, consulted: turn.consulted, operations: altered)
            }
        }
        var restored = seed
        try await restored.restore(proof, latest: live)
        for var session in [turn, restored] {
            let shared = try #require(session.checked.first { $0.composition?.parents.count == 2 })
            #expect(shared.composition?.parents == [.init(branch: 1, offset: 1), .init(branch: 2, offset: 0)])
            let point = try #require(shared.points.first)
            #expect(session.compositeDependencies(for: point.location).count == 2)
            let answer = try session.plan(.reply, model: f.model)
            let blocks = answer.input.blocks.filter { $0.text.contains("shared value") }
            try #require(blocks.count == 1)
            #expect(blocks[0].text.contains(#""parentRows":[[1,1],[2,0]]"#))
        }
    }

    @Test(arguments: [false, true])
    func onlyRetainedRowsRepairAClippedPage(_ compose: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let helper = RecordBindingTests()
        let long = String(repeating: "湖", count: 3000) + " end"
        let (seed, _) = try await helper.prepare(f, "Compare.", equalHues: true, ordinary: true, longNote: long)
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let menu = try Menu(turn)
        for offset in [0, 1] {
            let input = #"{"offset":\#(offset),"limit":2}"#
            if compose {
                let proposal = menu.proposal(#"{"limit":2}"#, input, link: "hue")
                _ = try await turn.evaluateComposite(proposal, latest: live, delivered: true)
            } else {
                _ = try await turn.evaluate(helper.read(menu.last, input, column: "note"), latest: live)
            }
            let actual = try #require(turn.checked.last?.page)
            #expect(actual.start == offset && actual.end == offset + 1 && actual.total == 2)
            #expect(turn.pendingPage == (offset == 0))
            if offset == 0 {
                let preview = try #require(turn.items.first { $0.text.contains(long) })
                #expect(!preview.text.contains("Studio-new") && preview.text.contains(#""nextOffset":1"#))
            }
        }
        let checkpoint = try turn.evidence()
        let disk = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        var restored = seed
        try await restored.restore(checkpoint, latest: { disk })
        #expect(!restored.pendingPage && restored.missingCount == 0)
        #expect(restored.items.contains { $0.text.contains(long) })
        #expect(restored.items.contains { $0.text.contains("Studio-new") })
    }

    @Test func aFoldedProjectionStillDependsOnItsUpstreamGrant() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let (seed, _) = try await RecordBindingTests().prepare(f, "Compare.", ordinary: true)
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let proposal = try Menu(turn).proposal()
        _ = try await turn.evaluateComposite(proposal, latest: live, delivered: true)
        let menu = try turn.plan(.lookup, model: f.model)
        try #require(try turn.toolDocumentHandles() == ["g1","g2","g3"])
        try turn.manageToolDocument("g2", action: "read", input: menu.input, dependencies: menu.dependencies)
        let read = try turn.plan(.lookup, model: f.model)
        let block = try #require(read.input.blocks.first { $0.citation == "read-g2" })
        #expect(block.text.contains("Studio-") && !block.text.contains("Harbor-"))
        let original = try #require(turn.checked.first?.target)
        let upstream = try turn.catalog.operation(original).dependency
        #expect(read.dependencies.blocks[block.citation]?.contains(upstream) == true)
        let brief = "Projection note"
        try turn.manageToolDocument("g2", action: "compress", summary: brief, input: read.input,
                                    dependencies: read.dependencies)
        let reply = try turn.plan(.reply, model: f.model)
        let summary = try #require(reply.input.blocks.first { $0.citation == "fold-g2" })
        #expect(summary.kind == .progress && summary.text == brief)
        #expect(reply.dependencies.blocks[summary.citation]?.contains(upstream) == true)
        let state = await live()
        let registry = ContinuityConversation(fixture: f).registry
        try reply.dependencies.validate(turn.request, state: state, registry: registry)
        var stale = state
        stale.detach([original.id])
        #expect(throws: (any Error).self) {
            try reply.dependencies.validate(turn.request, state: stale, registry: registry)
        }
    }

    @Test func overlongFinalPageUsesTheSameWholeRowContinuationAsADirectRead() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (turn, _) = try await RecordBindingTests().prepare(f, "Compare.", ordinary: true)
        let action = try #require(turn.catalog.operations.first)
        let page = try RecordRestriction(action, input: .object(["limit": .int(2)]), column: "note",
                                         local: true, permitsPaging: true)
        let huge = String(repeating: "🪴", count: 2400)
        let sample = CJ.object(["items": .array([.object(["note": .string("Retained")]),
                                                  .object(["note": .string(huge)])]),
                                "total": .int(2), "revision": .int(page.revision)])
        let result = try CompositeRead.Result(raw: sample, page: page, step: 1, index: 0, final: true, local: true,
                                              join: UUID(), parents: [.init(branch: 1, offset: 0)])
        let preview = try ComponentJSONDocument.decode(Data(result.preview.utf8), path: "preview")
        #expect(result.outcome == .partial && preview["partial"] == .bool(true))
        #expect(preview["items"] == .array([.object(["note": .string("Retained")])]))
        #expect(preview["returnedRows"] == .int(1) && preview["nextOffset"] == .int(1))
        #expect(result.coveredRows == 1)
        let large = CJ.object(["items": .array([.object(["note": .string(huge)])]),
                               "total": .int(1), "revision": .int(page.revision)])
        let intact = try CompositeRead.Result(raw: large, page: page, step: 1, index: 0, final: true, local: true,
                                              join: UUID(), parents: [.init(branch: 1, offset: 0)])
        #expect(intact.coveredRows == 1 && intact.outcome == .hit && intact.preview.contains(huge))
        let sensitive = CJ.object(["items": .array([.object(["note": .string("Bearer fixtureKey123456789")])]),
                                   "total": .int(1), "revision": .int(page.revision)])
        let stopped = try CompositeRead.Result(raw: sensitive, page: page, step: 0, index: 0, final: false, local: true,
                                               join: UUID(), parents: [])
        #expect(stopped.blocked && stopped.next.isEmpty && !stopped.preview.contains("fixtureKey"))
    }

    @Test func aKnownButUnsharedColumnCannotActAsAKeyOrAnOutput() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let live: @Sendable () async -> ServerState = { await f.service.store.snapshot() }
        let (seed, _) = try await RecordBindingTests().prepare(f, "Compare.", ordinary: true,
                                                               readerFields: ["title","note"])
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let menu = try Menu(turn)
        let valid = menu.proposal()
        for proposal in [
            menu.proposal(link: "hue"),
            valid.replacingOccurrences(of: #""match":"title""#, with: #""match":"hue""#),
            valid.replacingOccurrences(of: #""column":"note""#, with: #""column":"hue""#),
            menu.proposal(#"{"limit":2,"filter":{"hue":"red"}}"#)
        ] {
            let rejected = try await turn.evaluateComposite(proposal, latest: live, delivered: true)
            #expect(rejected?.gained == false && turn.reads == 0)
        }
        let permitted = try await turn.evaluateComposite(valid, latest: live, delivered: true)
        #expect(permitted?.verified == 2 && turn.reads == 3)
    }
}
#endif
