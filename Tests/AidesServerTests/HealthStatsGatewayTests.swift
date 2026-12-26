import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct HealthStatsGatewayTests {
    @Test func unboundAndForgedViewsCannotLeaveReports() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.path])
        let service = try await AidesService(host: host)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        let first = PairedDevice(name: "First"), second = PairedDevice(name: "Second")
        let area = Area(name: "Personal", icon: .book, sortOrder: 0)
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"health","name":"Health","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"polar","name":"Polar","entry":"connector/polar.json"}],
         "views":[{"id":"polar","name":"Review","entry":"views/polar.json","requires":["connector:polar"]}]}
        """#.utf8))
        let package = InstalledComponent(manifest: manifest, source: "fixture", hashes: [:], installation: UUID(),
                                         definitions: ["connector/polar.json": .object([:])])
        try await service.store.update { state in
            state.app.devices += [first, second]
            state.app.areas.append(area)
            state.installed = [package.storageKey: package]
            state.components.areaMembers = [area.id: [package.storageKey]]
        }
        let baseline = await service.store.snapshot()
        let workspace = try #require(baseline.workspaceID)
        let generation = try #require(package.generation)
        let inputs = HealthStatsTests()
        let request = inputs.request([
            "workspaceID": .id(workspace), "area": .id(area.id), "revision": .int(baseline.contextRevision ?? 0),
            "installation": .string(package.storageKey), "generation": .id(generation),
            "sources": .array([inputs.source("polar")]), "hostCapabilities": HostCapability.advertisement
        ])
        for device in [first.id, second.id] {
            await #expect(throws: ComponentAdapterError.denied) {
                try await gateway.manage(request, device: device, service: service)
            }
            for field in ["workspaceID", "area", "generation", "installation", "model", "input", "profile"] {
                let altered = CJ.object((request.objectValue ?? [:]).merging([field: .id(UUID())]) { _, new in new })
                await #expect(throws: (any Error).self) {
                    try await gateway.manage(altered, device: device, service: service)
                }
            }
        }
        await #expect(throws: (any Error).self) {
            try await gateway.manage(request, device: UUID(), service: service)
        }
        let latest = await service.store.snapshot()
        #expect(latest.components.receipts.isEmpty && latest.context.pageResults.isEmpty)
    }
}
