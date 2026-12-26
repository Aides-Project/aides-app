import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct EcoLinkReceiptTests {
    @Test func openOnlyFromPairedOriginAfterPickupAndRecheck() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try Host(environment: ["AIDES_DATA_DIR": directory.path])
        let service = try await AidesService(host: host)
        let area = Area(name: "Public", icon: .book, sortOrder: 0)
        let a = PairedDevice(name: "Mac A"), b = PairedDevice(name: "Mac B")
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"fixture","name":"Fixture","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"sec","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"report","name":"Report","entry":"view/report.json","requires":["connector:sec"]}]}
        """#.utf8))
        let definition = try JSONDecoder().decode(CJ.self, from: Data(#"""
        {"resources":[],"operations":[{"id":"filings","name":"Filings","effects":["read","outbound"],
         "availability":["view"],"input":{"type":"object","additionalProperties":false},
         "output":{"type":"object","additionalProperties":true},"execution":{"adapter":"host",
         "capability":"service","action":"read","profile":{"id":"sec"},"version":1}}]}
        """#.utf8))
        let op = try #require(definition["operations"]?.arrayValue?.first)
        let package = InstalledComponent(manifest: manifest, source: "fixture", hashes: [:], installation: UUID(),
            definitions: ["connector/source.json": definition, "view/report.json": .object([:])])
        var source = ComponentBinding(area: area.id, component: package.storageKey, kind: .connector, entry: "sec")
        var view = ComponentBinding(area: area.id, component: package.storageKey, kind: .view, entry: "report")
        source.generation = UUID()
        view.generation = UUID()
        let binding = source, page = view
        try await service.store.update { state in
            state.app.areas.append(area)
            state.app.devices += [a,b]
            state.installed = [package.storageKey: package]
            state.components.areaMembers = [area.id: [package.storageKey]]
            state.bindings = [binding,page]
            state.components.settings[binding.id] = .object(["operations": .array([.string("filings")]),
                                                            "resources": .array([])])
            state.components.settings[page.id] = .object(["connector": .id(binding.id), "connectorVersion": .int(binding.version)])
        }
        let url = "https://www.sec.gov/Archives/edgar/data/123/000000012324000001/0000000123-24-000001-index.htm"
        let digest = LocalImport.digest(Data(url.utf8))
        let result = CJ.object(["filings": .array([.object(["cik": .string("0000000123"),
            "accession": .string("0000000123-24-000001"), "url": .string(url)])])])
        for (origin, actor) in [(a,b), (b,a), (a,a), (b,b)] {
            let id = UUID()
            func request(_ hash: String) -> CJ {
                .object(["binding": .id(page.id), "version": .int(page.version), "area": .id(area.id),
                         "serviceLink": .object(["approval": .id(id), "digest": .string(hash)])])
            }
            try await service.store.update { state in
                let grant = try state.pageGrant(page, binding)
                let row: [String:CJ] = [
                    "status": .string("ok"), "serviceView": .bool(true), "source": .string("view"),
                    "operation": .string("filings"), "device": .id(origin.id), "approver": .id(actor.id),
                    "area": .id(area.id), "page": .id(page.id), "pageGeneration": page.generation.map(CJ.id) ?? .null,
                    "pageVersion": .int(page.version), "binding": .id(binding.id), "version": .int(binding.version),
                    "generation": binding.generation.map(CJ.id) ?? .null, "pageGrant": .string(grant)]
                state.components.receipts[id] = .object(row)
                let display = try ServiceDisplayUse(op, binding: binding, input: .object([:]), in: state)
                state.keepPageResult(result, id: id, serviceView: display)
            }
            if origin.id != actor.id {
                var waiting = await service.store.snapshot()
                #expect(waiting.context.serviceLinks[id] == nil)
                #expect(throws: (any Error).self) { try waiting.authorizeServiceLink(request(digest), device: origin.id) }
                let pickup = try await service.pickupPageResult(id, payload: request(digest), device: origin.id)
                #expect(pickup["data"] == result)
            }
            var state = await service.store.snapshot()
            let permit = try #require(state.context.serviceLinks[id])
            let snapshot = String(decoding: try state.workspaceSnapshot(), as: UTF8.self)
            #expect(!snapshot.contains(url) && !snapshot.contains(digest))
            let other = origin.id == a.id ? b.id : a.id
            #expect(throws: (any Error).self) { try state.authorizeServiceLink(request(digest), device: other) }
            #expect(throws: (any Error).self) { try state.authorizeServiceLink(request("wrong"), device: origin.id) }
            var revoked = state
            revoked.components.settings[binding.id] = .object(["operations": .array([])])
            #expect(throws: (any Error).self) { try revoked.authorizeServiceLink(request(digest), device: origin.id) }
            var disconnected = state
            disconnected.revokePendingDecisions(by: actor.id)
            #expect(disconnected.context.serviceLinks[id] == nil)
            var expired = state
            expired.context.serviceLinks[id] = .init(display: permit.display, expires: .distantPast,
                origin: origin.id, approver: actor.id, remaining: permit.remaining)
            #expect(throws: (any Error).self) { try expired.authorizeServiceLink(request(digest), device: origin.id) }
            let approved = try state.authorizeServiceLink(request(digest), device: origin.id)
            #expect(approved["serviceLink"] == request(digest)["serviceLink"])
            #expect((1...5000).contains(approved["milliseconds"]?.intValue ?? 0))
            #expect(throws: (any Error).self) { try state.authorizeServiceLink(request(digest), device: origin.id) }
        }
    }
}
