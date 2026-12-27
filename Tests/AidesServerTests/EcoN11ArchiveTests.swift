#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN11ArchiveTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_TEST_WORDPRESS_ARCHIVE"] != nil))
    func peerInstallationAndOfflineDraftRetention() async throws {
        let file = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_WORDPRESS_ARCHIVE"])
        let zip = try Data(contentsOf:URL(filePath:file))
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let registry = ComponentRegistry(workspace:service.host.directory,testImports:true)
        let gateway = OperationGateway(registry:registry)
        func manage(_ action: String, _ values: [String:CJ], device: UUID) async throws -> CJ {
            var fields = values
            fields["action"] = .string(action)
            fields["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
            return try await gateway.manage(.object(fields),device:device,service:service)
        }
        let archive: [String:CJ] = ["zip":.string(zip.base64EncodedString()),"hostCapabilities":HostCapability.advertisement]
        let installed = try await manage("install",archive,device:fixture.peer)
        let key = try installed.field("installation")
        let state = await service.store.snapshot()
        let package = try #require(state.installed?[key])
        try registry.verifyContents(package)
        #expect(package.manifest.id == "wordpress" && package.github == nil)
        #expect(package.hostRequirements["ecosystemServices"] == .int(2))
        let definition = try package.fixtureConnector("wordpress")
        let operations = try #require(definition["operations"]?.arrayValue)
        let routes = ServiceHost.adapters.flatMap { $0.routes }.filter { $0.profile == "wordpress" }
        #expect(operations.count == routes.count + 2)
        for op in operations where op["connection"] != nil {
            let route = try #require(routes.first { op["id"] == .string($0.operation) })
            #expect(op["execution"]?["action"] == .string(route.action))
            #expect(Set(op["availability"]?.strings ?? []) == route.callers)
            #expect(Set(op["input"]?["properties"]?.objectValue?.keys.map { $0 } ?? []) == route.inputs)
            #expect(route.methods == ["appPassword"])
            #expect(route.scopes.contains("posts.read"))
            #expect(!route.uses.contains(.cloudModel))
        }
        let activation: [String:CJ] = [
            "activationVersion":.int(1),"workspaceID":.id(try #require(state.workspaceID)),
            "area":.id(try #require(fixture.project.areaID)),"installation":.string(key),
            "generation":.id(try #require(package.generation)),"version":.string(package.manifest.version),
            "hostCapabilities":HostCapability.advertisement,"intent":.object([:]),
            "presentationVersions":.array(NativePresentation.supported.map(CJ.int))
        ]
        let proposal = try await manage("activationPreview",activation,device:fixture.owner)
        var approval = activation
        approval["digest"] = proposal["digest"]
        approval["requestID"] = .id(UUID())
        _ = try await manage("activate",approval,device:fixture.owner)
        let active = await service.store.snapshot()
        #expect(active.components.connections.isEmpty && active.components.rules.isEmpty)
        let local = try #require(active.bindings?.first { $0.kind == .connector && $0.entry == "local" })
        let ops = try #require(package.definition(local)?["operations"]?.arrayValue)
        let write = try #require(ops.first { $0["id"] == .string("save") }?["execution"])
        let store = try active.grantedDataset(local,execution:write)
        let install = try #require(package.installation)
        let id = UUID()
        let input = CJ.object(["revision":.int(store.revision),"records":.array([
            .object(["id":.id(id),"title":.string("Meeting"),"body":.string("Local only")])
        ])])
        try await service.store.update { current in
            var drafts = try current.grantedDataset(local,execution:write)
            _ = try drafts.perform(write,input:input,effects:["create"],installation:install)
            current.components.datasets[drafts.id] = drafts
        }
        let old = ["zip":CJ.string(zip.base64EncodedString()),"installation":.string(key),
                   "hostCapabilities":HostCapability.capabilities(for:"0.8.2")]
        await #expect(throws: StorageError.self) { try await manage("install",old,device:fixture.peer) }
        let preserved = await service.store.snapshot()
        #expect(preserved.installed?[key]?.generation == package.generation)
        _ = try await manage("uninstall",["installation":.string(key)],device:fixture.owner)
        let removed = await service.store.snapshot()
        #expect(removed.installed?[key] == nil)
        let retained = try #require(removed.components.datasets[store.id])
        #expect(retained.manager == nil)
        #expect(retained.records["posts"]?.first?["id"] == .id(id))
    }
}
#endif
