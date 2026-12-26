import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct GroupRollupGatewayTests {
    @Test func twoClientsCannotGuessPagesOrSwitchInstallations() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.path])
        let service = try await AidesService(host: host)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        let owner = PairedDevice(name: "First"), remote = PairedDevice(name: "Second")
        let area = Area(name: "Web", icon: .book, sortOrder: 0)
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"website-analytics","name":"Website Analytics","schemaVersion":1,
         "minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"ga4","name":"GA4","entry":"connector/ga4.json"}]}
        """#.utf8))
        let package = InstalledComponent(manifest: manifest, source: "sample", hashes: [:], installation: UUID(),
                                         definitions: ["connector/ga4.json": .object([:])])
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let generation = try #require(package.generation)
        try await service.store.update { state in
            state.app.devices += [owner, remote]
            state.app.areas.append(area)
            state.installed = [package.storageKey: package]
            state.components.areaMembers = [area.id: [package.storageKey]]
        }
        let selection = CJ.object(["binding": .id(UUID()), "version": .int(1), "resource": .string("1/2")])
        let fields: [String:CJ] = [
            "action": .string("websiteComparison"), "area": .id(area.id), "workspaceID": .id(workspace),
            "installation": .string(package.storageKey), "generation": .id(generation), "days": .int(7),
            "endDate": .string("2026-03-02"), "sources": .object(["ga4": selection]),
            "presentationVersions": .array([.int(3)]), "hostCapabilities": HostCapability.advertisement
        ]
        let request = CJ.object(fields)
        for device in [owner.id, remote.id] {
            let result = try await gateway.manage(request, device: device, service: service)
            #expect(result["status"] == .string("unavailable"))
            #expect(result["columns"]?["ga4"] == .object(["status": .string("denied")]))
            for key in ["workspaceID", "generation", "installation", "operation", "execution"] {
                let changed = CJ.object(fields.merging([key: .id(UUID())]) { _, new in new })
                await #expect(throws: (any Error).self) {
                    try await gateway.manage(changed, device: device, service: service)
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
