#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN12ArchiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_YOUTUBE_ARCHIVE"] != nil))
    func pairedInstallAndRemovalRespectBothServiceContracts() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_YOUTUBE_ARCHIVE"])
        let zip = try Data(contentsOf:URL(filePath:path))
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let registry = ComponentRegistry(workspace:service.host.directory,testImports:true)
        let gateway = OperationGateway(registry:registry)
        func manage(_ request: [String:CJ], _ device: UUID) async throws -> CJ {
            var input = request
            input["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
            return try await gateway.manage(.object(input),device:device,service:service)
        }
        let install: [String:CJ] = ["action":.string("install"),"zip":.string(zip.base64EncodedString()),
                                    "hostCapabilities":HostCapability.advertisement]
        let response = try await manage(install,fixture.peer)
        let key = try response.field("installation")
        let snapshot = await service.store.snapshot()
        let package = try #require(snapshot.installed?[key])
        try registry.verifyContents(package)
        #expect(package.github == nil && package.manifest.id == "youtube")
        #expect(package.hostRequirements["ecosystemServices"] == .int(2))
        for entry in ["youtubepublic","youtube"] {
            let definition = try #require(package.definitions?["connector/" + entry + ".json"])
            let operations = try #require(definition["operations"]?.arrayValue)
            let routes = ServiceHost.adapters.flatMap { $0.routes }.filter { $0.profile == entry }
            #expect(routes.count == operations.count && !operations.isEmpty)
            for operation in operations {
                let route = try #require(routes.first { operation["id"] == .string($0.operation) })
                #expect(operation["execution"]?["action"] == .string(route.action))
                #expect(Set(operation["availability"]?.strings ?? []) == route.callers)
                #expect(Set(operation["input"]?["properties"]?.objectValue?.keys.map { $0 } ?? []) == route.inputs)
                #expect(route.uses == [.display])
                #expect(!HostContract.permits(operation,"agent"))
            }
        }
        // Archive inspection remains available without enabling an unapproved service.
        let search = CJ.object(["installation": .string(key), "entry": .string("youtubepublic")])
        #expect(snapshot.manualServiceScopes(search) == nil)
        var stale = install
        stale["installation"] = .string(key)
        stale["hostCapabilities"] = HostCapability.capabilities(for:"0.8.2")
        let old = stale
        await #expect(throws:StorageError.self) { try await manage(old,fixture.owner) }
        let unchanged = await service.store.snapshot()
        #expect(unchanged.installed?[key]?.generation == package.generation)
        _ = try await manage(["action":.string("uninstall"),"installation":.string(key)],fixture.owner)
        let removed = await service.store.snapshot()
        #expect(removed.installed?[key] == nil)
    }
}
#endif
