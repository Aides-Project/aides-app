import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ListPagingTests {
    @Test func foldingOneCellDoesNotExposeItsEditorViaAnotherCellOnTheSameOperation() {
        var status = TurnSession.PlanningStatus()
        status.editor = ["a": .init(writeHandle: "write", preview: 1),
                         "b": .init(writeHandle: "write", preview: 2)]
        status.rows = [.preview("History"), .preview("Old cell"), .editor("a", "Edit old"),
                       .preview("New cell"), .editor("b", "Edit new")]
        let narrow = status.render(handles: ["write"], previews: 2)
        #expect(!narrow.contains("Old cell") && !narrow.contains("Edit old"))
        #expect(narrow.contains("New cell") && narrow.contains("Edit new"))
        #expect(status.editor["a"]?.visible(handles: ["write"], droppingPreviews: 2) == false)
        #expect(!status.render(handles: [], previews: 2).contains("Edit new"))
        #expect(!status.render(handles: ["write"], previews: 3).contains("Edit new"))
    }

    @Test func allFittingPagesSurviveAndReuseMovesAnOlderPageBackIntoView() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let helper = RecordBindingTests()
        var (turn, claim) = try await helper.prepare(fixture, "Review the Harbor titles.",
                                                    only: "Harbor", extraRows: 80)
        let store = fixture.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        _ = try turn.prepareLookup(model: fixture.model)
        let offer = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
        let pages = (0..<8).map { index in
            #"{"op":"read_operation","handle":"\#(offer.handle)","input":{"offset":\#(index * 10),"limit":10,"filter":{"hue":"blue"}},"column":"title"}"#
        }
        _ = try await turn.evaluate(#"{"requests":[\#(pages.joined(separator: ","))]}"#, latest: latest)
        let all = try turn.plan(.lookup, model: fixture.model).input.reviewableText()
        for index in 0..<8 { #expect(all.contains("Row \(index * 10 + 3) ")) }
        var narrow = fixture.model
        narrow.contextLength = 4096
        let initial = try turn.plan(.lookup, model: narrow).input.reviewableText()
        #expect(initial.contains("Row 73 ") && !initial.contains("Row 3 "))
        _ = try await turn.evaluate(#"{"requests":[\#(pages[0])]}"#, latest: latest)
        let again = try turn.plan(.lookup, model: narrow).input.reviewableText()
        #expect(again.contains("Row 3 ") && !again.contains("Private0"))
        #expect((await latest()).agentReceipts(claim.run.id).count == 8)
    }

    @Test(arguments: [true, false])
    func latePageInWideTableRestoresOnlyTheRequestedColumn(_ ordinary: Bool) async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let helper = RecordBindingTests()
        let (seed, claim) = try await helper.prepare(fixture, "Return the later Harbor notes.",
            ordinary: ordinary, extraRows: 150, extraColumns: 18)
        var turn = seed
        let store = fixture.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        try #require(turn.request.permitsListPaging)
        _ = try turn.prepareLookup(model: fixture.model)
        let offer = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
        #expect(offer.name.contains("row name = input.filter.title"))
        #expect(offer.name.contains("hue,note,title}"))
        let input = #"{"limit":40,"offset":100,"filter":{"hue":"blue"}}"#
        _ = try await turn.evaluate(helper.read(offer.handle, input, column: "note"), latest: latest)
        let saved = try turn.evidence()
        let frame = try turn.plan(.lookup, model: fixture.model).input.reviewableText()
        #expect(frame.contains("Harbor-103") && frame.contains("Harbor-142"))
        #expect(!frame.contains("rowsOmitted") && !frame.contains("Private100"))
        var restored = seed
        try await restored.restore(saved, latest: latest)
        let reply = try restored.plan(.reply, model: fixture.model)
        let references = reply.input.blocks.filter { $0.kind == .reference }
        try #require(references.count == 1)
        let page = try AppJSON.decoder().decode(CJ.self, from: Data(references[0].text.utf8))
        #expect(page["total"] == .int(150) && page["applied"]?["offset"] == .int(100))
        let rows = try #require(page["items"]?.arrayValue)
        #expect(rows == (103...142).map { CJ.object(["note": .string("Harbor-\($0)")]) })
        #expect((await latest()).agentReceipts(claim.run.id).count == 1)
    }

    @Test func oversizedPlanningPageFoldsWholeAndCanBeReadInSmallerParts() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let helper = RecordBindingTests()
        let (seed, claim) = try await helper.prepare(fixture, "Check the Harbor titles.",
            only: "Harbor", extraRows: 100)
        var turn = seed
        let store = fixture.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        _ = try turn.prepareLookup(model: fixture.model)
        let offer = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
        let input = #"{"limit":100,"filter":{"hue":"blue"}}"#
        _ = try await turn.evaluate(helper.read(offer.handle, input, column: "title"), latest: latest)
        let wide = try turn.plan(.lookup, model: fixture.model).input.reviewableText()
        #expect(wide.contains("Row 3 ") && wide.contains("Row 102 "))
        var narrow = fixture.model
        narrow.contextLength = 4096
        let small = try turn.plan(.lookup, model: narrow)
        let folded = try small.input.reviewableText()
        #expect(!folded.contains("湖") && folded.contains("folded") && folded.contains("smaller page"))
        #expect(small.trace.omissions.contains("Earlier lookup previews did not fit."))
        let again = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
        let last = #"{"limit":1,"offset":99,"filter":{"hue":"blue"}}"#
        _ = try await turn.evaluate(helper.read(again.handle, last, column: "title"), latest: latest)
        let frame = try turn.plan(.lookup, model: narrow).input.reviewableText()
        #expect(frame.contains("Row 102 ") && !frame.contains("Row 3 "))
        #expect((await latest()).agentReceipts(claim.run.id).count == 2)
    }

    @Test func partialReceiptRestoresWholeRowsAndResumesAtFirstMissingCell() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let helper = RecordBindingTests()
        let (seed, claim) = try await helper.prepare(fixture, "Check the Harbor titles.",
            only: "Harbor", extraRows: 310)
        var turn = seed
        let store = fixture.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        _ = try turn.prepareLookup(model: fixture.model)
        let offer = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
        let input = #"{"limit":200,"offset":100,"filter":{"hue":"blue"}}"#
        _ = try await turn.evaluate(helper.read(offer.handle, input, column: "title"), latest: latest)
        let saved = try turn.evidence()
        let row = try #require((await latest()).agentReceipts(claim.run.id).first?.1)
        let preview = try #require(row["preview"]?.stringValue)
        #expect(preview.utf8.count <= 8192 && !preview.contains("Private"))
        let result = try AppJSON.decoder().decode(CJ.self, from: Data(preview.utf8))
        let cells = try #require(result["items"]?.arrayValue)
        let next = try #require(result["nextOffset"]?.intValue)
        #expect(!cells.isEmpty && cells.count < 200 && result["partial"] == .bool(true))
        #expect(result["total"] == .int(310) && result["returnedRows"] == .int(cells.count))
        #expect(next == 100 + cells.count && result["offset"] == .int(100))
        for (i, cell) in cells.enumerated() {
            let title = "Row \(103 + i) " + String(repeating: "湖", count: 16)
            #expect(cell == .object(["title": .string(title)]))
        }
        var restored = seed
        try await restored.restore(saved, latest: latest)
        let plan = try restored.plan(.lookup, model: fixture.model)
        let status = try #require(plan.input.blocks.first(where: { $0.text.contains("nextOffset") }))
        #expect(status.text.contains(preview + " [partial result]"))
        #expect((await latest()).agentReceipts(claim.run.id).count == 1)
        let read = try #require(restored.offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
        let after = #"{"limit":1,"offset":\#(next),"filter":{"hue":"blue"}}"#
        _ = try await restored.evaluate(helper.read(read.handle, after, column: "title"), latest: latest)
        let more = try restored.plan(.lookup, model: fixture.model).input.reviewableText()
        #expect(more.contains("Row \(next + 3) "))
        #expect((await latest()).agentReceipts(claim.run.id).count == 2)
    }

    @Test func longFirstCellKeepsExactlyOneValueAndTheNextRow() throws {
        let proof = try RecordRestriction(SubagentPagedScopeTests.action(),
            input: .object(["limit": .int(2), "offset": .int(200)]),
            column: "title", local: true, permitsPaging: true)
        let first = CJ.object(["title": .string(String(repeating: "海", count: 3000))])
        let cells = CJ.array([first, .object(["title": .string("Second")])])
        let raw = CJ.object(["revision": .int(9), "total": .int(202), "items": cells])
        let safe = try AgentProjection.localResult(proof.project(raw))
        let retained = try proof.projectedReceipt(safe, bytes: JSONEncoder.sortedComponent(safe))
        let result = try AppJSON.decoder().decode(CJ.self, from: Data(retained.excerpt.utf8))
        #expect(retained.clipped && result["nextOffset"] == .int(201))
        #expect(result["partial"] == .bool(true) && result["returnedRows"] == .int(1))
        #expect(result["items"] == .array([first]))
    }

    @Test func longProjectedCellSurvivesDiskAndReadsInUTF8PagesWithoutAnotherGatewayCall() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let helper = RecordBindingTests()
        let body = String(repeating: "湖", count: 3000) + " tail 🌊"
        let (seed, claim) = try await helper.prepare(fixture, "Read the East note in Harbor.",
            only: "Harbor", ordinary: true, longNote: body)
        let store = fixture.service.store
        var turn = seed
        _ = try turn.prepareLookup(model: fixture.model)
        let offer = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
        let input = #"{"limit":1,"filter":{"title":"East"}}"#
        _ = try await turn.evaluate(helper.read(offer.handle, input, column: "note"), latest: { await store.snapshot() })
        let checkpoint = try turn.evidence()
        let disk = try #require(try StateStore<ServerState>.readExisting(directory: fixture.service.host.directory))
        let receipt = try #require(disk.agentReceipts(claim.run.id).first?.1["preview"]?.stringValue)
        #expect(receipt.utf8.count > RecordRestriction.receiptBytes)
        #expect(receipt.contains(body) && !receipt.contains("Q17") && !receipt.contains("hue"))
        #expect(turn.checked.last?.outcome == .hit)
        let wide = try turn.plan(.lookup, model: fixture.model)
        #expect(wide.input.blocks.contains { $0.text.contains(body) })
        #expect(!wide.input.blocks.contains { $0.text.contains("reviewedCell") })
        var restored = seed
        try await restored.restore(checkpoint, latest: { disk })
        try #require(try restored.toolDocumentHandles() == ["g1"])
        var narrow = fixture.model
        narrow.contextLength = 4096
        var menu = try restored.plan(.lookup, model: narrow)
        #expect(!menu.input.blocks.contains { $0.text.contains(body) })
        var collected = Data()
        var pages = 0
        while collected.count < receipt.utf8.count {
            try restored.manageToolDocument("g1", action: "read", offset: collected.count,
                input: menu.input, dependencies: menu.dependencies)
            menu = try restored.plan(.lookup, model: narrow)
            let page = try #require(menu.input.blocks.first { $0.citation == "read-g1" })
            try #require(!page.text.isEmpty)
            #expect(ContextBudget(model: narrow, purpose: .lookup).accommodates(menu.input))
            collected.append(contentsOf: page.text.utf8)
            pages += 1
        }
        #expect(pages > 1 && collected.elementsEqual(receipt.utf8))
        #expect((await store.snapshot()).agentReceipts(claim.run.id).count == 1)
        var revoked = disk
        let target = try #require(restored.checked.last?.target)
        revoked.bindings?.removeAll { $0.id == target.id }
        let registry = ComponentRegistry(workspace: fixture.service.host.directory)
        #expect(throws: StorageError.self) {
            try menu.dependencies.validate(restored.request, state: revoked, registry: registry)
        }
    }

    @Test(arguments: [true, false])
    func onlyCurrentPagedGrantsCanPassTheLegacyEnd(_ local: Bool) throws {
        let action = SubagentPagedScopeTests.action()
        func page(_ offset: Int, _ limit: Int, enabled: Bool = true) throws -> RecordRestriction {
            try RecordRestriction(action, input: .object(["offset": .int(offset), "limit": .int(limit)]),
                                  column: "title", local: local, permitsPaging: enabled)
        }
        #expect(try page(100, 100).offset == 100)
        #expect(throws: LookupFailure.self) { try page(100, 1, enabled: false) }
        #expect(try page(100, 500).limit == 500)
        #expect(throws: LookupFailure.self) { try page(0, 101, enabled: false) }
        #expect(throws: LookupFailure.self) { try page(100, 501) }
        #expect(throws: LookupFailure.self) { try page(RecordRestriction.maximumPosition, 1) }
        #expect(throws: LookupFailure.self) { try page(Int.max, 2) }
    }

    @Test(arguments: [60, 100, 200])
    func continuedPageIsBoundAcrossTheOldBoundary(_ end: Int) throws {
        let action = SubagentPagedScopeTests.action()
        let fields = CJ.object(["offset": .int(end - 60), "limit": .int(60)])
        let proof = try RecordRestriction(action, input: fields, column: nil, local: true, permitsPaging: true)
        let rows = (0..<60).map { CJ.object(["id": .string("row\($0)"), "title": .string("Repeat")]) }
        let result = CJ.object(["revision": .int(9), "total": .int(300), "partial": .bool(true), "items": .array(rows)])
        let projection = try SubagentProtocol.json(proof.project(result))
        let read = Lookup(op: .read_operation, handle: nil, query: nil, filter: nil, input: fields)
        var receipt = VerifiedEvidence.Read(operation: .read_operation, target: action.location,
            fingerprint: try read.key(for: action.location), outcome: .hit, points: [.init(action.location, projection)])
        #expect(try proof.continuation(receipt, result: result) == nil)
        let next = try #require(try proof.continuation(receipt, result: result, continuing: true))
        #expect(next == .object(["offset": .int(end), "limit": .int(60)]))
        receipt.nextTeamOffset = end
        if end == 60 {
            let old = try RecordRestriction.continuedPage(receipt, projection: projection, revision: 9)
            #expect(old == .object(["offset": .int(60), "limit": .int(40)]))
        } else {
            #expect(throws: CheckpointError.self) {
                try RecordRestriction.continuedPage(receipt, projection: projection, revision: 9)
            }
        }
        receipt.nextTeamLimit = 60
        let restored = try AppJSON.decoder().decode(VerifiedEvidence.Read.self, from: AppJSON.encoder().encode(receipt))
        #expect(try RecordRestriction.continuedPage(restored, projection: projection, revision: 9) == next)
        receipt.nextTeamLimit = 61
        #expect(throws: CheckpointError.self) {
            try RecordRestriction.continuedPage(receipt, projection: projection, revision: 9)
        }
    }
}
