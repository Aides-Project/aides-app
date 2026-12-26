import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoTimeCSVAccessTests {
    /// Isolated transport. A running entry, unrelated project and a repeated
    /// record share the response. Only two distinct completed rows may leave.
    private func projection() async throws -> CJ {
        let scope = try TogglScope(subject: "9", selector: "200-0")
        let client = TogglTrack(scope: scope) { command, path, query in
            guard case .get = command, path == ["me","time_entries"],
                  query.map(\.value) == ["2026-01-01T00:00:00Z", "2026-01-02T00:00:00Z"]
            else { throw ComponentAdapterError.denied }
            let response = #"""
            [
             {"id":1,"user_id":9,"workspace_id":200,"project_id":null,"description":"=SUM(1,2)","tags":["@a"],"at":"2026-01-02T01:00:00Z","start":"2026-01-01T23:45:00Z","stop":"2026-01-02T00:15:00Z","duration":1800},
             {"id":2,"user_id":9,"workspace_id":200,"project_id":null,"description":"open","at":"2026-01-01T01:00:00Z","start":"2026-01-01T01:00:00Z","stop":null,"duration":-1},
             {"id":3,"user_id":9,"workspace_id":200,"project_id":8,"description":"wrong-project"},
             {"id":4,"user_id":9,"workspace_id":200,"project_id":null,"description":"zero","at":"2026-01-01T02:00:00Z","start":"2026-01-01T02:00:00Z","stop":null,"duration":0},
             {"id":4,"user_id":9,"workspace_id":200,"project_id":null,"description":"zero","at":"2026-01-01T02:00:00Z","start":"2026-01-01T02:00:00Z","stop":null,"duration":0}
            ]
            """#
            return ServiceResponse(status: 200, headers: [:], body: Data(response.utf8))
        }
        return try await client.report("compare", input: .object([
            "from": .string("2026-01-01T00:00:00Z"), "until": .string("2026-01-02T00:00:00Z")
        ]), name: "Fixture")
    }

    @Test func completedRowsMatchProjectedCSV() async throws {
        let result = try await projection()
        let report = try #require(ComparisonReport(source: .toggl, result: result, resources: ["200-0"]))
        #expect(report.rows.map { $0["id"]?.stringValue } == ["1", "4"])
        let csv = String(decoding: try #require(report.csv()), as: UTF8.self)
        #expect(csv.contains(#"1800,"[text] =SUM(1,2)","[text] @a""#))
        #expect(csv.contains(#",0,"zero","","200","0","Toggl Track""#))
        #expect(!csv.contains("wrong-project"))
        #expect(!csv.contains("open"))
        #expect(!csv.contains("version"))
    }

    @Test func manualAccountAndProjectStayPinnedForPairedExport() async throws {
        let result = try await projection()
        let report = try #require(ComparisonReport(source: .toggl, result: result, resources: ["200-0"]))
        let digest = LocalImport.digest(try #require(report.csv()))
        let area = Area(name: "Work", icon: .book, sortOrder: 0)
        let host = PairedDevice(name: "Host"), origin = PairedDevice(name: "Client")
        let workspace = UUID(), installation = UUID(), connection = UUID(), ticket = UUID()
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"time-tracker","name":"Fixture","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.2.0",
         "connectors":[{"id":"toggl","name":"Source","entry":"connector/toggl.json"}],
         "views":[{"id":"report","name":"Report","entry":"view/report.json","requires":["connector:toggl"]}]}
        """#.utf8))
        let definition = try JSONDecoder().decode(CJ.self, from: Data(#"""
        {"resources":[{"id":"root","type":"resource"}],"connections":[{"id":"toggl","origin":"https://api.track.toggl.com"}],
         "operations":[{"id":"compare","name":"Compare","effects":["read","outbound"],"availability":["view"],
         "connection":"toggl","resources":["root"],"input":{"type":"object","additionalProperties":false},
         "output":{"type":"object","additionalProperties":true},"execution":{"adapter":"host",
         "capability":"service","action":"read","profile":{"id":"toggl"},"version":1}}]}
        """#.utf8))
        let op = try #require(definition["operations"]?.arrayValue?.first)
        let package = InstalledComponent(manifest: manifest, source: "fixture", hashes: [:], installation: installation,
            definitions: ["connector/toggl.json": definition, "view/report.json": .object([:])])
        var binding = ComponentBinding(area: area.id, component: package.storageKey, kind: .connector, entry: "toggl")
        var page = ComponentBinding(area: area.id, component: package.storageKey, kind: .view, entry: "report")
        binding.generation = UUID()
        page.generation = UUID()
        var state = ServerState()
        state.workspaceID = workspace
        state.app.areas = [area]
        state.app.devices = [host, origin]
        var board = DeviceBoard()
        board.host = host.id
        var profile = DeviceProfile(host.id, alias: "Host", enabled: true)
        profile.verifiedHost = true
        board.profiles = [profile]
        state.devices = board
        state.installed = [package.storageKey: package]
        state.components.areaMembers = [area.id: [package.storageKey]]
        state.bindings = [binding, page]
        var account: [String:CJ] = [
            "id": .id(connection), "generation": .id(UUID()), "owner": .id(host.id), "workspace": .id(workspace),
            "installation": .id(installation), "entry": .string("toggl"), "declaration": .string("toggl"),
            "origin": .string("https://api.track.toggl.com"), "method": .string("token"), "subject": .string("9"),
            "privateNetwork": .bool(false), "name": .string("Test"), "permissions": .array([.string("entries.read")])]
        state.components.connections[connection] = .object(account)
        let uses = CJ.array([.string("display"), .string("storage")])
        var settings: [String:CJ] = ["operations": .array([.string("compare")]),
            "connection": .id(connection), "resources": .array([.string("200-0")]),
            "dataPurposes": uses, "resourcePurposes": .object(["200-0": uses])]
        state.components.settings[binding.id] = .object(settings)
        state.components.settings[page.id] = .object(["connector": .id(binding.id), "connectorVersion": .int(binding.version)])
        let display = try ServiceDisplayUse(op, binding: binding, input: .object([:]), in: state)
        let grant = try state.pageGrant(page, binding)
        state.components.receipts[ticket] = .object([
            "status": .string("ok"), "serviceView": .bool(true), "source": .string("view"),
            "operation": .string("compare"), "device": .id(origin.id), "approver": .id(host.id),
            "area": .id(area.id), "page": .id(page.id), "pageGeneration": page.generation.map(CJ.id) ?? .null,
            "pageVersion": .int(page.version), "binding": .id(binding.id), "version": .int(binding.version),
            "generation": binding.generation.map(CJ.id) ?? .null, "pageGrant": .string(grant)])
        let request = CJ.object(["binding": .id(page.id), "version": .int(page.version), "area": .id(area.id),
            "comparisonExport": .object(["approval": .id(ticket), "digest": .string(digest)])])
        state.keepPageResult(result, id: ticket, serviceView: display)
        #expect(state.context.comparisonExports[ticket]?.digest == digest)
        #expect(throws: (any Error).self) { try state.authorizeComparisonExport(request, device: host.id) }
        #expect(throws: (any Error).self) { try state.authorizeComparisonExport(request, device: origin.id) }
        let collected = state.context.pageResults.removeValue(forKey: ticket)
        let pickup = try #require(collected)
        #expect(pickup.data == result)
        var rotated = state
        account["generation"] = .id(UUID())
        rotated.components.connections[connection] = .object(account)
        #expect(throws: (any Error).self) { try rotated.authorizeComparisonExport(request, device: origin.id) }
        var revoked = state
        settings["resourcePurposes"] = .object(["200-0": .array([.string("display")])])
        revoked.components.settings[binding.id] = .object(settings)
        #expect(throws: (any Error).self) { try revoked.authorizeComparisonExport(request, device: origin.id) }
        #expect(try state.authorizeComparisonExport(request, device: origin.id)["digest"] == .string(digest))
        #expect(throws: (any Error).self) { try state.authorizeComparisonExport(request, device: origin.id) }
    }
}
