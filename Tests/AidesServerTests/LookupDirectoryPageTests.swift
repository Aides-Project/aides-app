import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct LookupDirectoryPageTests {
    @Test func operationDescriptionPagesPreserveEveryScalarAndNeverRunATool() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let registry = ContinuityConversation(fixture: f).registry
        let area = try #require(f.chat.areaID)
        let store = f.service.store
        let manifest = #"{"id":"longschema","name":"Example","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0","connectors":[{"id":"source","name":"Preview","entry":"connector/ops.json"}]}"#
        let detail = String(repeating: "湖", count: 1170)
        let connector = """
        {"datasets":[{"id":"set","version":1,"collections":[{"id":"rows","schema":{"type":"object"}}]}],
         "operations":[{"id":"browse","name":"Browse","input":{"type":"object","description":"\(detail)"},"output":{"type":"object"},
         "availability":["agent"],"effects":["read"],"execution":{"adapter":"storage","collection":"rows","action":"list"}}]}
        """
        let package = LocalImport(source: "longschema", files: [
            "component.json": Data(manifest.utf8), "connector/ops.json": Data(connector.utf8)
        ])
        try await store.update { state in
            try registry.install(package, state: &state)
            let pack = try #require(state.installed?.values.first { $0.manifest.id == "longschema" })
            state.components.areaMembers?[area, default: []].append(pack.storageKey)
            let binding = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "source")
            let definition = try #require(pack.definition(binding)?["datasets"]?.list.first)
            let data = ComponentDataset(area: area, name: "Cards", definition: definition, manager: pack.installation)
            state.components.datasets[data.id] = data
            try state.bind(binding)
            state.components.settings[binding.id] = .object(["dataset": .id(data.id), "operations": .array([.string("browse")])])
            state.revise()
        }
        let claim = try await ContinuityConversation(fixture: f).submit("Review the available fields.")
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let input = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model, registry: registry,
                                         base: input, componentStore: store, componentHost: f.service.host)
        _ = try turn.plan(.lookup, model: f.model)
        let handle = try #require(turn.offers.first { $0.name.contains("Browse") }?.handle)
        let action = try #require(turn.catalog.operations.first { $0.id == "browse" })
        func describe(_ offset: Int) -> String {
            #"{"requests":[{"op":"describe_operation","handle":"\#(handle)","offset":\#(offset)}]}"#
        }
        var text = ""
        var offset = 0
        repeat {
            let page = try action.schemaPage(offset: offset, local: true)
            try #require(page.end > offset && page.end <= offset + 1600)
            _ = try await turn.evaluate(describe(offset), latest: live)
            let projection = try turn.plan(.lookup, model: f.model).input.blocks.map(\.text).joined(separator: "\n")
            #expect(projection.contains(page.text) && !projection.contains("�"))
            text += page.text
            if page.end == page.total { break }
            #expect(projection.contains("Next offset \(page.end)."))
            if offset == 0 {
                await #expect(throws: LookupFailure.self) { try await turn.evaluate(describe(page.end + 1), latest: live) }
            }
            offset = page.end
        } while true
        #expect(text.contains(detail) && turn.checked.count == 3 && turn.verifiedCount == 0)
        #expect((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test func schemaOffsetsCannotRevealAColumnOutsideTheSelectedSlot() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (turn, _) = try await RecordBindingTests().prepare(f, "Check cards.", ordinary: true, readerFields: ["title"])
        let action = try #require(turn.catalog.operations.first { $0.id == "browse" })
        try #require(action.projectedList)
        for local in [false, true] {
            let page = try action.schemaPage(offset: 0, local: local)
            #expect(page.text.contains("filter {title}") && !page.text.contains("note") && !page.text.contains("hue"))
            #expect(throws: LookupFailure.self) { try action.schemaPage(offset: page.total, local: local) }
        }
    }

    @Test func wideListsRetainTheHandleAndExposeEveryAllowedColumnBeforeReading() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let helper = RecordBindingTests()
        let (seed, claim) = try await helper.prepare(f, "Check the Harbor note.", ordinary: true, extraColumns: 120)
        var turn = seed
        var model = f.model
        model.contextLength = 4096
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        _ = try turn.prepareLookup(model: model)
        let offer = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
        try #require(offer.name.contains("describe_operation") && !offer.name.contains("attribute"))
        let action = try #require(turn.catalog.operations.first { $0.id == "browse" && $0.title.contains("Harbor") })
        try #require(!action.projectedList && action.listFieldNames.count == 123)
        var text = ""
        var offset = 0
        repeat {
            let page = try action.schemaPage(offset: offset, local: true)
            let request = #"{"requests":[{"op":"describe_operation","handle":"\#(offer.handle)","offset":\#(offset)}]}"#
            _ = try await turn.evaluate(request, latest: live)
            let input = try turn.plan(.lookup, model: model).input
            // The wire envelope escapes the quotation marks of the JSON schema.
            let frame = try input.reviewableText()
            try #require(input.blocks.contains { $0.text.contains(page.text) })
            let wire = try #require(frame.split(separator: "\n").first { $0.contains("schema UTF-8") })
            let decoded = try AppJSON.decoder().decode(CJ.self, from: Data(wire.utf8))
            try #require(decoded["text"]?.stringValue?.contains(page.text) == true)
            #expect(!frame.contains("Harbor-old") && !frame.contains("Harbor-new"))
            text += page.text
            if page.end == page.total { break }
            try #require(frame.contains("Next offset \(page.end).") && page.end > offset)
            offset = page.end
        } while true
        #expect(offset > 0 && text.contains(action.listMenuFields) && text.hasSuffix("hue,note,title}"))
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        let input = #"{"limit":1,"filter":{"title":"East"}}"#
        _ = try await turn.evaluate(helper.read(offer.handle, input, column: "note"), latest: live)
        let reply = try turn.plan(.reply, model: model).input.reviewableText()
        #expect(reply.contains("Harbor-old") && !reply.contains("Harbor-new"))
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
    }

    @Test func laterSkillAndDocumentHandlesRequireThePageAndCurrentPermission() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root, lookup: false)
        let area = try #require(f.pin.scope.areaID)
        var files = [String: Data]()
        let methods = (0..<15).map { i in
            let path = "skills/guide\(i)/SKILL.md"
            files[path] = Data("---\nname: guide\(i)\ndescription: Index guide.\n---\nInstruction \(i)".utf8)
            return #"{"id":"guide\#(i)","name":"Index guide \#(i)","entry":"\#(path)"}"#
        }
        for i in 0..<8 {
            files["skills/guide0/references/card\(i).md"] = Data("Reference \(i)".utf8)
        }
        let manifest = #"{"schemaVersion":1,"id":"indexes","name":"Indexes","minAidesVersion":"0.7.0","version":"1.0.0","skills":[\#(methods.joined(separator: ","))]}"#
        files["component.json"] = Data(manifest.utf8)
        let registry = f.registry
        try registry.install(LocalImport(source: "indexes", files: files), state: &f.state)
        let component = try #require(f.state.installed?.values.first { $0.manifest.id == "indexes" })
        f.state.components.areaMembers?[area, default: []].append(component.storageKey)
        for i in 0..<15 {
            try f.state.bind(.init(area: area, component: component.storageKey, kind: .skill, entry: "guide\(i)"))
        }
        let binding = f.first.binding
        for i in 0..<18 {
            f.state.documents?.append(.init(binding: binding, name: "Report-\(i).md", digest: "sample\(i)", version: 1))
        }
        var pin = f.pin
        pin.basis = nil
        pin.basisVersion = nil
        try pin.freeze(work: f.work, model: f.model, in: f.state)
        f.state.context.requests[f.work.id] = pin
        let latest = fixedState(f.state)
        let input = try ChatContextPreparation.prepare(work: f.work, model: f.model, snapshot: f.state)
        var turn = try await TurnSession(pin, latest: latest, work: f.work, model: f.model, registry: registry, base: input)
        _ = try turn.plan(.lookup, model: f.model)
        let guide = try #require(turn.catalog.skills.last { $0.binding.component == component.storageKey })
        let doc = try #require(turn.catalog.resources.last { $0.document.name.hasPrefix("Report-") })
        #expect(!turn.offers.contains { $0.handle == guide.handle || $0.handle == doc.handle })
        for n in 0..<3 {
            let batch = #"{"requests":[{"op":"search_skills","query":"Index guide","offset":\#(n * 6)},{"op":"list_resources","query":"Report-","offset":\#(n * 8)}]}"#
            _ = try await turn.evaluate(batch, latest: latest)
            let frame = try turn.plan(.lookup, model: f.model).input.reviewableText()
            if n == 0 { #expect(frame.contains("Next offset 6.") && frame.contains("Next offset 8.")) }
            if n == 2 { #expect(frame.contains("3 of 15 matches.") && frame.contains("2 of 18 matches.")) }
        }
        #expect(turn.offers.contains { $0.handle == guide.handle })
        #expect(turn.offers.contains { $0.handle == doc.handle })
        #expect(f.audit.opened.isEmpty && turn.items.isEmpty)
        let guide0 = try #require(turn.catalog.skills.first { $0.binding.entry == "guide0" })
        let load = #"{"requests":[{"op":"load_skill","handle":"\#(guide0.handle)"}]}"#
        _ = try await turn.evaluate(load, latest: latest)
        _ = try turn.plan(.lookup, model: f.model)
        let tail = #"{"requests":[{"op":"search_skills","query":"card","offset":6}]}"#
        _ = try await turn.evaluate(tail, latest: latest)
        let frame = try turn.plan(.lookup, model: f.model).input.reviewableText()
        #expect(frame.contains("2 of 8 matches.") && !frame.contains("Reference 7"))
        let card = try #require(turn.offers.first { $0.op == "read_resource" && $0.name.hasSuffix("card7.md") })
        let fetch = #"{"requests":[{"op":"read_resource","handle":"\#(card.handle)"}]}"#
        _ = try await turn.evaluate(fetch, latest: latest)
        #expect(turn.items.contains { $0.text == "Reference 7" })
        var revoked = f.state
        revoked.documents?.removeAll { $0.id == doc.document.id }
        _ = try turn.plan(.lookup, model: f.model)
        let search = #"{"requests":[{"op":"search_resources","handle":"\#(doc.handle)","query":"test"}]}"#
        await #expect(throws: (any Error).self) { try await turn.evaluate(search, latest: fixedState(revoked)) }
        #expect(f.audit.opened == [guide0.binding.id])
    }

    @Test func memoryPagesUseAuthorizedOrderBeforeFittingAndSurviveRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var state = ServerState()
        var ids = Set<UUID>()
        for n in 0..<19 {
            var note = ContextNote(scope: .global, value: "Sample card \(n)")
            note.version = 1
            state.context.notes[note.id] = note
            ids.insert(note.id)
        }
        var hidden = ContextNote(scope: .global, value: "Sample card not available")
        hidden.status = .candidate
        state.context.notes[hidden.id] = hidden
        let f = try LookupFixture(root, initialState: state, lookup: false)
        var turn = try await f.session()
        let latest = fixedState(f.state)
        func search(_ offset: Int) -> String {
            #"{"requests":[{"op":"search_memory","query":"Sample card","offset":\#(offset)}]}"#
        }
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(search(0), latest: latest)
        let first = try turn.plan(.lookup, model: f.model).input.reviewableText()
        #expect(first.contains("8 of 19 matches. Next offset 8."))
        #expect(turn.pendingPage && turn.verifiedCount == 8)
        _ = try await turn.evaluate(search(16), latest: latest)
        let saved = try turn.evidence()
        let archive = String(decoding: try AppJSON.encoder().encode(saved), as: UTF8.self)
        #expect(!archive.contains("Sample card"))
        var restored = try await f.retry(from: saved, consumed: turn.calls)
        #expect(restored.pendingPage && restored.verifiedCount == 11)
        var live = f.state
        live.context.requests[f.work.id] = restored.request
        _ = try restored.plan(.lookup, model: f.model)
        _ = try await restored.evaluate(search(8), latest: fixedState(live))
        #expect(restored.verifiedIDs == ids && !restored.pendingPage)
        let middle = try restored.plan(.lookup, model: f.model).input.reviewableText()
        #expect(middle.contains("Next offset 16.") && !middle.contains("not available"))
        let again = try await restored.evaluate(search(0), latest: fixedState(live))
        #expect(!again.duplicateOnly && restored.verifiedCount == 19)
        #expect(try restored.evidence().checked(for: restored.request).operations.count == 3)
    }

    @Test func documentSearchCanGoPastThreeAndTheFirstHundredLexicalHits() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, contents: String(repeating: "pilgrim ", count: 2_300), lookup: false)
        let latest = fixedState(f.state)
        var turn = try await f.session()
        _ = try turn.plan(.lookup, model: f.model)
        let first = #"{"requests":[{"op":"search_resources","handle":"r1","query":"pilgrim"}]}"#
        let second = #"{"requests":[{"op":"search_resources","handle":"r1","query":"pilgrim","offset":3}]}"#
        _ = try await turn.evaluate(first, latest: latest)
        let page = try turn.plan(.lookup, model: f.model).input.reviewableText()
        #expect(page.contains("Next offset 3.") && turn.pendingPage)
        _ = try await turn.evaluate(second, latest: latest)
        let menu = try turn.plan(.lookup, model: f.model).input.reviewableText()
        #expect(menu.contains("Next offset 6.") && !menu.contains("Next offset 3."))
        let receipts = try turn.evidence().checked(for: f.pin).operations
        #expect(receipts.map(\.points.count) == [3, 3])
        #expect(Set(receipts.flatMap(\.points).map(\.location)).count == 6)
        let again = try await turn.evaluate(first, latest: latest)
        #expect(!again.duplicateOnly && turn.checked.count == 2)
        try Data("Changed".utf8).write(to: f.registry.file(f.first.id))
        await #expect(throws: StorageError.self) { try await turn.evaluate(second, latest: latest) }

        let corpus = (1...120).map { n in
            Passage(location: .init(f.first.id, position: "\(n)"), name: "Navigation", text: "harbor")
        }
        let tail = LibrarySearch("harbor missing", in: corpus, passageOffset: 117)
        #expect(tail.total == 120 && tail.hits.map(\.location.position) == ["118", "119", "120"])
    }

    @Test(arguments: ["rows", "group"])
    func csvOffsetKeepsFilterAndCitationThroughRestart(_ operation: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let body = (100..<143).map { "card\($0),label\($0)" }.joined(separator: "\n")
        let f = try LookupFixture(root, file: "cards.csv", contents: "card,label\n" + body, lookup: false)
        var turn = try await f.session()
        let latest = fixedState(f.state)
        for offset in [0, 20, 40] {
            let menu = try turn.plan(.lookup, model: f.model).input.reviewableText()
            if offset > 0 { #expect(menu.contains("Next offset \(offset).")) }
            let proposal = #"{"requests":[{"op":"query_records","handle":"r1","filter":{"operation":"\#(operation)","field":"card"},"offset":\#(offset)}]}"#
            _ = try await turn.evaluate(proposal, latest: latest)
            #expect(turn.pendingPage == (offset != 40))
        }
        let saved = try turn.evidence()
        let restored = try await f.retry(from: saved, consumed: turn.calls)
        let values = restored.items.filter { $0.source.id == f.first.id }
        #expect(values.map { $0.text.split(separator: "\n").count } == [20, 20, 3])
        #expect(values.last?.source.position == "records:\(operation):0:all:40")
        #expect(values.last?.text.contains("card142") == true)
        let other = #"{"requests":[{"op":"query_records","handle":"r1","filter":{"operation":"\#(operation)","field":"label"},"offset":40}]}"#
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(other, latest: latest)
        #expect(turn.checked.count == 4 && turn.pendingPage)
    }

    @Test func csvPageKeepsWholeRowsAtByteBoundaryAndDoesNotTruncateLegacyReplies() throws {
        let first = "A," + String(repeating: "湖", count: 2_000)
        let second = "A," + String(repeating: "水", count: 1_000)
        let text = "name,note\n" + first + "\nB,other\n" + second
        let rows = RecordFilter(operation: .rows, field: "name", equals: "A")
        let page1 = try rows.page(in: text, offset: 0)
        let page2 = try rows.page(in: text, offset: 1)
        #expect(page1.value == first && page1.total == 2)
        #expect(page2.value == second && page2.total == 2)
        #expect(throws: StorageError.self) { try rows.page(in: text, offset: 0, paged: false) }
        let oversized = "name,note\nA," + String(repeating: "湖", count: 3_000)
        #expect(throws: StorageError.self) { try rows.page(in: oversized, offset: 0, paged: false) }
    }

    @Test func authorizedCSVCanReadAPageAfterFiveThousandAndRestoreOneLongRow() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = String(repeating: "Blue lagoon ", count: 12)
        let title = String(repeating: "Regional heading ", count: 5)
        let row = name + "," + String(repeating: "湖", count: 3000) + "⚓"
        let text = title + ",detail\n" + String(repeating: "other,early\n", count: 5000) + row + "\nlast,final"
        let f = try LookupFixture(root, file: "long.csv", contents: text, lookup: false)
        var turn = try await f.session()
        let lookup = #"{"requests":[{"op":"query_records","handle":"r1","filter":{"operation":"rows","field":"\#(title)"},"offset":5000}]}"#
        let specific = #"{"requests":[{"op":"query_records","handle":"r1","filter":{"operation":"rows","field":"\#(title)","equals":"\#(name)"}}]}"#
        #expect(throws: (any Error).self) { try Lookup.parse(specific, continuing: false) }
        let filter = try #require(try Lookup.parse(specific).first?.filter)
        #expect(throws: StorageError.self) { try filter.page(in: text, offset: 0, paged: false) }
        #expect(try filter.page(in: text, offset: 0).value == row)
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(lookup, latest: fixedState(f.state))
        #expect(try turn.plan(.lookup, model: f.model).input.reviewableText().contains("Next offset 5001."))
        let restored = try await f.retry(from: turn.evidence(), consumed: turn.calls)
        #expect(restored.items.contains { $0.source.position == "records:rows:0:all:5000" && $0.text == row })
        let last = lookup.replacingOccurrences(of: "5000", with: "5001")
        _ = try await turn.evaluate(last, latest: fixedState(f.state))
        #expect(turn.items.contains { $0.text == "last,final" })
    }

    @Test func oneLongAuthorizedFactIsNotSkippedAndDocumentSearchHonorsLaterTerms() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let value = "Mooring " + String(repeating: "港湾明细", count: 450) + "⚓"
        let f = try LookupFixture(root, note: ContextNote(scope: .global, value: value), lookup: false)
        var turn = try await f.session()
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(#"{"requests":[{"op":"search_memory","query":"Mooring"}]}"#, latest: fixedState(f.state))
        #expect(!turn.pendingPage && turn.items.contains { $0.text == value && $0.kind == .memory })
        let restored = try await f.retry(from: turn.evidence(), consumed: turn.calls)
        #expect(restored.items.contains { $0.text == value && $0.kind == .memory })
        let query = (1...48).map { "missing\($0)" }.joined(separator: " ") + " harbor"
        let frame = #"{"requests":[{"op":"search_resources","handle":"r1","query":"\#(query)"}]}"#
        #expect(throws: (any Error).self) { try Lookup.parse(frame, continuing: false) }
        let term = try #require(try Lookup.parse(frame).first?.query)
        let page = Passage(location: .init(f.first.id, position: "1"), name: "Navigation", text: "harbor")
        let result = LibrarySearch(term, in: [page], passageOffset: 0)
        #expect(!result.degraded && result.hits == [page])
    }

    @Test func rejectsAmbiguousOffsetsAndDoesNotUpgradeOlderRequests() throws {
        for fields in [
            #""op":"search_memory","query":"terms""#,
            #""op":"search_skills","query":"terms""#,
            #""op":"list_resources""#,
            #""op":"search_resources","handle":"r1","query":"terms""#,
            #""op":"describe_operation","handle":"o1""#,
            #""op":"query_records","handle":"r1","filter":{"operation":"rows","field":"title"}"#
        ] {
            let frame = #"{"requests":[{\#(fields),"offset":8}]}"#
            #expect(try Lookup.parse(frame).first?.offset == 8)
            #expect(throws: (any Error).self) { try Lookup.parse(frame, continuing: false) }
            for bad in ["-1", "null", "1.5", "false", #""8""#, #"0,"offset":8"#] {
                let malformed = #"{"requests":[{\#(fields),"offset":\#(bad)}]}"#
                #expect(throws: (any Error).self) { try Lookup.parse(malformed) }
            }
        }
        let count = #"{"requests":[{"op":"query_records","handle":"r1","filter":{"operation":"count","field":"name"},"offset":1}]}"#
        #expect(throws: (any Error).self) { try Lookup.parse(count) }
        let exact = Lookup(op: .search_memory, handle: nil, query: "two words", filter: nil)
        let spaced = Lookup(op: .search_memory, handle: nil, query: "two  words", filter: nil)
        let literal = try exact.key(for: nil)
        #expect(try spaced.key(for: nil) != literal)
    }
}
