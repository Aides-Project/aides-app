#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Set AIDES_TEST_CANVA_ARCHIVE to the verified test ZIP. Unreviewed installs
/// must remain unable to acquire Canva credentials even when the UI loads.
struct EcoN10ArchiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_CANVA_ARCHIVE"] != nil))
    func pairedInstallationContractRollbackAndRemoval() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_CANVA_ARCHIVE"])
        let bytes = try Data(contentsOf:URL(filePath:path))
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let registry = ComponentRegistry(workspace:service.host.directory,testImports:true)
        let gateway = OperationGateway(registry:registry)
        func invoke(_ request: [String:CJ], _ device: UUID) async throws -> CJ {
            var parameters = request
            parameters["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
            return try await gateway.manage(.object(parameters),device:device,service:service)
        }
        let install: [String:CJ] = ["action":.string("install"),"zip":.string(bytes.base64EncodedString()),
                                   "hostCapabilities":HostCapability.advertisement]
        let key = try await invoke(install,fixture.peer).field("installation")
        let installed = await service.store.snapshot()
        let package = try #require(installed.installed?[key])
        try registry.verifyContents(package)
        #expect(package.github == nil)
        #expect(package.manifest.id == "canva")
        #expect(package.hostRequirements["ecosystemServices"] == .int(2))
        #expect(EcoN10.reviewedMCP.isEmpty)
        let definition = try package.fixtureConnector("canva")
        let operations = try #require(definition["operations"]?.arrayValue)
        let routes = ServiceHost.adapters.flatMap { $0.routes }.filter { $0.profile == "canva" }
        #expect(routes.count == 12 && operations.count == 13)
        for op in operations {
            #expect(!HostContract.permits(op,"automation"))
            #expect(!HostContract.permits(op,"agent"))
            if op["id"] == .string("list") {
                #expect(op["execution"]?["capability"] == .string("file"))
                #expect(op["connection"] == nil)
                continue
            }
            let route = try #require(routes.first { op["id"] == .string($0.operation) })
            #expect(op["execution"]?["action"] == .string(route.action))
            #expect(Set(op["availability"]?.strings ?? []) == route.callers)
            #expect(Set(op["input"]?["properties"]?.objectValue?.keys.map { $0 } ?? []) == route.inputs)
        }
        var stale = install
        stale["installation"] = .string(key)
        stale["hostCapabilities"] = HostCapability.capabilities(for:"0.8.2")
        let old = stale
        await #expect(throws:StorageError.self) { try await invoke(old,fixture.owner) }
        let unchanged = await service.store.snapshot()
        #expect(unchanged.installed?[key]?.generation == package.generation)
        _ = try await invoke(["action":.string("uninstall"),"installation":.string(key)],fixture.owner)
        let removed = await service.store.snapshot()
        #expect(removed.installed?[key] == nil)
    }
}
#endif
