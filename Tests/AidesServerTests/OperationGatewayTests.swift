import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OperationGatewayTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    @Test func allNineLookupsUseTheSameCurrentClaimAndSourceBoundary() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try LookupFixture(root.appending(path: "resources"), file: "A.csv",
                                        contents: "topic,number\nOffline,2\n", manual: false)
        let latest = fixedState(fixture.state)
        var session = try await fixture.session()
        _ = try session.plan(.lookup, model: fixture.model)
        let first = #"{"requests":[{"op":"list_resources"},{"op":"search_skills","query":"specification"},{"op":"load_skill","handle":"s1"}]}"#
        _ = try await session.evaluate(first, latest: latest)
        _ = try session.plan(.lookup, model: fixture.model)
        let second = #"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"},{"op":"query_records","handle":"r1","filter":{"operation":"count","field":"topic"}}]}"#
        _ = try await session.evaluate(second, latest: latest)
        _ = try session.plan(.lookup, model: fixture.model)
        _ = try await session.consume(#"{"requests":[{"op":"read_resource","handle":"p1"}]}"#, latest: latest)
        let reads = fixture.audit.recorded.filter { Lookup.Operation(rawValue: $0.action) != nil }
        #expect(reads.map(\.action) == ["list_resources", "search_skills", "load_skill", "search_resources", "query_records", "read_resource"])
        #expect(reads.count == session.reads && Set(reads.map(\.id)).count == session.reads)
        #expect(reads.allSatisfy {
            $0.scope.run == fixture.work.id && $0.scope.origin == fixture.pin.origin &&
                $0.scope.attempt == fixture.pin.attemptID && $0.scope.area == fixture.pin.scope.areaID &&
                $0.scope.device == fixture.pin.deviceID && $0.outcome == .completed && $0.fingerprint.count == 64
        })
        #expect(fixture.audit.physicalReads.filter { $0 == fixture.first.id }.count >= 3)
        let restored = try await fixture.retry(from: session.evidence(), consumed: 3)
        let reopened = fixture.audit.recorded.filter { $0.scope.attempt == restored.request.attemptID && Lookup.Operation(rawValue: $0.action) != nil }
        #expect(reopened.map(\.id) == reads.dropFirst(2).map(\.id))
        #expect(restored.reads == 4 && restored.request.attemptID != fixture.pin.attemptID)

        let note = ContextNote(scope: .global, value: "Check blueberries")
        var history = try LookupFixture(root.appending(path: "history"), note: note)
        history.state.app.chats[0].messages.insert(Message("Blueberries", role: .user), at: 0)
        var local = try await history.session()
        _ = try local.plan(.lookup, model: history.model)
        let query = #"{"requests":[{"op":"search_memory","query":"blueberries"},{"op":"search_history","query":"Blueberries"}]}"#
        _ = try await local.evaluate(query, latest: fixedState(history.state))
        _ = try local.plan(.lookup, model: history.model)
        _ = try await local.evaluate(#"{"requests":[{"op":"read_history","handle":"h1"}]}"#, latest: fixedState(history.state))
        let direct = history.audit.recorded.filter { Lookup.Operation(rawValue: $0.action) != nil }
        #expect(direct.map(\.action) == ["search_memory", "search_history", "read_history"])
        #expect(history.audit.physicalReads.isEmpty)
    }

    @Test func selectionPrefetchFallbackAndPairedPreviewCannotBorrowAnotherPrincipal() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root.appending(path: "manual"), question: "Hello", chooseBoth: true)
        var session = try await f.session()
        // A short greeting does not change the granted menu. The model can
        // still answer without requesting any further source.
        #expect(session.needsLookup && session.reads == 0)
        #expect(f.audit.recorded.map(\.action).filter { $0.hasPrefix("selected_") } == ["selected_skill", "selected_document"])
        _ = try session.plan(.lookup, model: f.model)
        let direct = try await session.evaluate(#"{"action":"answer"}"#, latest: fixedState(f.state))
        #expect(direct.answer && session.reads == 0)
        #expect(!f.audit.recorded.contains { Lookup.Operation(rawValue: $0.action) != nil })
        let gateway = OperationGateway(registry: f.registry)
        let draft = OptionsRequest(f.state.app.chats[0])
        let text = try gateway.preview(draft, target: f.first.id, revision: "0", device: f.pin.deviceID, in: f.state)
        #expect(text.contains("Offline evidence"))
        let event = try #require(f.audit.recorded.last)
        #expect(event.action == "page_preview" && event.scope.run == nil && event.scope.device == f.pin.deviceID)
        var revoked = f.state
        revoked.app.devices = []
        let before = f.audit.physicalReads
        #expect(throws: (any Error).self) {
            try gateway.preview(draft, target: f.first.id, revision: "0", device: f.pin.deviceID, in: revoked)
        }
        #expect(throws: (any Error).self) { try gateway.inventory(revoked, device: f.pin.deviceID) }
        #expect(f.audit.physicalReads == before)

        let auto = try LookupFixture(root.appending(path: "auto"), question: "Review Standard", manual: false)
        var turn = try await auto.session()
        _ = try turn.plan(.lookup, model: auto.model)
        let latest = fixedState(auto.state)
        let prior = auto.audit.physicalReads
        try await turn.fallback(after: .invalidResponse, latest: latest)
        #expect(turn.planningIncomplete && turn.missingCount > 0)
        #expect(turn.reads == 0 && auto.audit.physicalReads == prior)
        #expect(!auto.audit.recorded.contains { Lookup.Operation(rawValue: $0.action) != nil })

        // Only a proposal on the actual menu can trigger those reads.
        var requested = try await auto.session()
        _ = try requested.plan(.lookup, model: auto.model)
        let source = try #require(requested.catalog.resources.first { $0.document.id == auto.first.id })
        let document = try #require(requested.offers.first { $0.op == "search_resources" && $0.handle == source.handle })
        let skill = try #require(requested.offers.first { $0.op == "load_skill" })
        let request = #"{"requests":[{"op":"search_resources","handle":"\#(document.handle)","query":"Offline"},{"op":"load_skill","handle":"\#(skill.handle)"}]}"#
        _ = try await requested.evaluate(request, latest: latest)
        let reads = auto.audit.recorded.filter { Lookup.Operation(rawValue: $0.action) != nil }
        #expect(reads.map(\.action) == ["search_resources", "load_skill"])
        #expect(requested.reads == reads.count && reads.allSatisfy {
            $0.scope.run == auto.work.id && $0.scope.device == auto.pin.deviceID &&
                $0.scope.attempt == auto.pin.attemptID && $0.outcome == .completed
        })
    }

    @Test func swappedDocumentAndForgedFrozenSelectionFailBeforeConsumption() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: "Hello", chooseBoth: true)
        let gateway = OperationGateway(registry: f.registry)
        var fake = f.pin
        fake.selection?.documents.append(f.missing.id)
        #expect(throws: StorageError.self) { try gateway.runCatalog(for: fake, in: f.state, local: true, checking: nil) }
        #expect(f.audit.physicalReads.isEmpty)
        let file = f.registry.file(f.first.id)
        let twin = root.appending(path: "copy")
        try FileManager.default.moveItem(at: file, to: twin)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: twin)
        await #expect(throws: StorageError.self) { try await f.session() }
        #expect(f.audit.recorded.last?.action == "selected_document" && f.audit.recorded.last?.outcome == .failed)
    }
}
