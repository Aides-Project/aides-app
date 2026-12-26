import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoCSVExportTests {
    @Test func originatingClientsCanExportOnlyTheirOwnApprovedResult() throws {
        let area = Area(name: "Public", icon: .book, sortOrder: 0)
        let a = PairedDevice(name: "Mac A"), b = PairedDevice(name: "Mac B")
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"fixture","name":"Fixture","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"worldbank","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"report","name":"Report","entry":"view/report.json","requires":["connector:worldbank"]}]}
        """#.utf8))
        let definition = try JSONDecoder().decode(CJ.self, from: Data(#"""
        {"resources":[],"operations":[{"id":"compare","name":"Compare","effects":["read","outbound"],
         "availability":["view"],"input":{"type":"object","additionalProperties":false},
         "output":{"type":"object","additionalProperties":true},"execution":{"adapter":"host",
         "capability":"service","action":"read","profile":{"id":"worldbank"},"version":1}}]}
        """#.utf8))
        let op = try #require(definition["operations"]?.arrayValue?.first)
        let package = InstalledComponent(manifest: manifest, source: "fixture", hashes: [:], installation: UUID(),
            definitions: ["connector/source.json": definition, "view/report.json": .object([:])])
        var binding = ComponentBinding(area: area.id, component: package.storageKey, kind: .connector, entry: "worldbank")
        var page = ComponentBinding(area: area.id, component: package.storageKey, kind: .view, entry: "report")
        binding.generation = UUID()
        page.generation = UUID()
        var base = ServerState()
        base.workspaceID = UUID()
        base.app.areas = [area]
        base.app.devices = [a,b]
        base.installed = [package.storageKey: package]
        base.components.areaMembers = [area.id: [package.storageKey]]
        base.bindings = [binding,page]
        let displayOnly: CJ = .object(["operations": .array([.string("compare")]), "resources": .array([])])
        base.components.settings[binding.id] = .object(["operations": .array([.string("compare")]),
            "resources": .array([]), "dataPurposes": .array([.string("display"), .string("storage")])])
        base.components.settings[page.id] = .object(["connector": .id(binding.id), "connectorVersion": .int(binding.version)])
        let display = try ServiceDisplayUse(op, binding: binding, input: .object([:]), in: base)
        let result = CJ.object(["items": .array([.object(["year": .int(2020), "economy": .string("AUS"),
            "indicator": .string("GDP"), "unit": .string("USD"), "value": .int(0)])])])
        let digest = LocalImport.digest(try #require(ComparisonReport(source: .worldbank, result: result)?.csv()))
        for (origin, actor) in [(a,b), (b,a), (b,b), (a,a)] {
            let id = UUID()
            var state = base
            let grant = try state.pageGrant(page, binding)
            let row: [String:CJ] = [
                "status": .string("ok"), "serviceView": .bool(true), "source": .string("view"),
                "operation": .string("compare"), "device": .id(origin.id), "approver": .id(actor.id),
                "area": .id(area.id), "page": .id(page.id), "pageGeneration": page.generation.map(CJ.id) ?? .null,
                "pageVersion": .int(page.version), "binding": .id(binding.id), "version": .int(binding.version),
                "generation": binding.generation.map(CJ.id) ?? .null, "pageGrant": .string(grant)]
            state.components.receipts[id] = .object(row)
            func request(_ hash: String) -> CJ {
                .object(["binding": .id(page.id), "version": .int(page.version), "area": .id(area.id),
                         "comparisonExport": .object(["approval": .id(id), "digest": .string(hash)])])
            }
            var narrowed = state
            narrowed.components.settings[binding.id] = displayOnly
            let limited = try ServiceDisplayUse(op, binding: binding, input: .object([:]), in: narrowed)
            narrowed.keepPageResult(result, id: id, serviceView: limited)
            #expect(narrowed.context.comparisonExports.isEmpty)
            state.keepPageResult(result, id: id, serviceView: display)
            let permit = try #require(state.context.comparisonExports[id])
            #expect(!permit.valid(in: state, now: permit.expires))
            #expect(!String(decoding: try state.workspaceSnapshot(), as: UTF8.self).contains(digest))
            if origin.id != actor.id {
                #expect(throws: (any Error).self) { try state.authorizeComparisonExport(request(digest), device: actor.id) }
                #expect(throws: (any Error).self) { try state.authorizeComparisonExport(request(digest), device: origin.id) }
                state.context.pageResults[id] = nil // Simulate the originating client's one-shot pickup.
            }
            var revoked = state
            revoked.components.settings[binding.id] = displayOnly
            #expect(throws: (any Error).self) { try revoked.authorizeComparisonExport(request(digest), device: origin.id) }
            var disconnected = state
            disconnected.revokePendingDecisions(by: origin.id)
            #expect(disconnected.context.comparisonExports[id] == nil)
            #expect(throws: (any Error).self) { try state.authorizeComparisonExport(request("changed"), device: origin.id) }
            let approved = try state.authorizeComparisonExport(request(digest), device: origin.id)
            #expect(approved["digest"] == .string(digest))
            #expect(throws: (any Error).self) { try state.authorizeComparisonExport(request(digest), device: origin.id) }
        }
    }
}
