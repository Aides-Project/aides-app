#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN16ArchiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_ECONOMICS_ARCHIVE"] != nil))
    func reviewedRoutesAndIsolatedArchiveLifecycle() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_ECONOMICS_ARCHIVE"])
        let zip = try Data(contentsOf: URL(filePath: path))
        let batch = try ComponentArchive.unpack(zip)
        let (manifest, definitions) = try PackageContract(files: batch.files).validate()
        let entry = try manifest.fixtureConnectorPath("worldbank")
        let operations = try #require(definitions[entry]?["operations"]?.arrayValue)
        let live = ServiceHost.adapters.flatMap { $0.routes }.filter { $0.profile == "worldbank" }
        #expect(operations.count == 5)
        #expect(live.count == operations.count)
        for op in operations {
            let route = try #require(live.first(where: { op["id"] == .string($0.operation) }))
            #expect(Set(op["availability"]?.strings ?? []) == route.callers)
            #expect(Set(op["input"]?["properties"]?.objectValue?.keys.map { $0 } ?? []) == route.inputs)
            #expect(route.uses.contains(.storage) == (route.operation == "compare"))
            #expect(route.uses.contains(.cloudModel) == route.callers.contains("agent"))
            #expect(!HostContract.permits(op, "automation"))
            let endpoint = try route.publicEndpoint(for: op)
            #expect(endpoint.host == "api.worldbank.org")
        }
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let registry = ComponentRegistry(workspace: service.host.directory, testImports: true)
        let gateway = OperationGateway(registry: registry)
        func perform(_ request: [String: CJ], _ device: UUID) async throws -> CJ {
            var fields = request
            fields["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
            return try await gateway.manage(.object(fields), device: device, service: service)
        }
        let reply = try await perform(["action": .string("install"), "zip": .string(zip.base64EncodedString()),
                                       "hostCapabilities": HostCapability.advertisement], fixture.owner)
        let key = try reply.field("installation")
        let installed = await service.store.snapshot()
        let record = try #require(installed.installed?[key])
        #expect(record.github == nil)
        #expect(record.manifest.id == manifest.id)
        #expect(record.hostRequirements["ecosystemServices"] == .int(2))
        try registry.verifyContents(record)
        let oldClient: [String: CJ] = ["action": .string("install"), "installation": .string(key),
                                        "zip": .string(zip.base64EncodedString()),
                                        "hostCapabilities": HostCapability.capabilities(for: "0.8.2")]
        await #expect(throws: StorageError.self) { try await perform(oldClient, fixture.peer) }
        let kept = await service.store.snapshot()
        #expect(kept.installed?[key]?.generation == record.generation)
        _ = try await perform(["action": .string("uninstall"), "installation": .string(key)], fixture.peer)
        let removed = await service.store.snapshot()
        #expect(removed.installed?[key] == nil)
    }
}
#endif
