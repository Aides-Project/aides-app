#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN15ArchiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_TRAVEL_ARCHIVE"] != nil))
    func archiveActivationRetentionAndPeerRemoval() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_TRAVEL_ARCHIVE"])
        let zip = try Data(contentsOf: URL(filePath: path))
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory, testImports: true)
        let gateway = OperationGateway(registry: registry)
        func manage(_ action: String, _ fields: [String:CJ], _ device: UUID) async throws -> CJ {
            var request = fields
            request["action"] = .string(action)
            request["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
            return try await gateway.manage(.object(request), device: device, service: service)
        }
        let archive: [String:CJ] = ["zip": .string(zip.base64EncodedString()), "hostCapabilities": HostCapability.advertisement]
        let reply = try await manage("install", archive, f.owner)
        let key = try reply.field("installation")
        let installed = await service.store.snapshot()
        let record = try #require(installed.installed?[key])
        try registry.verifyContents(record)
        #expect(record.github == nil && record.manifest.id == "travel")
        #expect(record.hostRequirements["ecosystemServices"] == .int(2))
        let activation: [String:CJ] = [
            "activationVersion": .int(1), "workspaceID": .id(try #require(installed.workspaceID)),
            "area": .id(try #require(f.project.areaID)), "installation": .string(key),
            "generation": .id(try #require(record.generation)), "version": .string(record.manifest.version),
            "hostCapabilities": HostCapability.advertisement, "intent": .object([:]),
            "presentationVersions": .array(NativePresentation.supported.map(CJ.int))
        ]
        let preview = try await manage("activationPreview", activation, f.peer)
        var approval = activation
        approval["requestID"] = .id(UUID())
        approval["digest"] = preview["digest"]
        _ = try await manage("activate", approval, f.peer)
        let state = await service.store.snapshot()
        let local = try #require(state.bindings?.first { $0.kind == .connector && $0.entry == "itinerary" })
        let ops = try #require(record.definition(local)?["operations"]?.arrayValue)
        let review = try #require(ops.first { $0["id"] == .string("review") })
        let grant = try LocalDatasetUse.grant(review, binding: local, state: state)
        #expect(!grant.allowed.contains(.cloudModel) && !grant.allowed.contains(.localModel))
        #expect(state.components.connections.isEmpty && state.components.rules.isEmpty)
        let write = try #require(ops.first { $0["id"] == .string("savetrip") }?["execution"])
        let dataset = try state.grantedDataset(local, execution: write)
        let installation = try #require(record.installation)
        let trip = UUID()
        let input: CJ = .object(["revision": .int(dataset.revision), "records": .array([
            .object(["id": .id(trip), "title": .string("Tokyo"), "archived": .bool(false)])
        ])])
        // Seed one synthetic user record in the disposable test resource.
        try await service.store.update { current in
            var set = try current.grantedDataset(local, execution: write)
            try EcoN15.validate(input, execution: write, dataset: set, binding: local.id, in: current)
            _ = try set.perform(write, input: input, effects: ["create"], installation: installation)
            current.components.datasets[set.id] = set
        }
        let old = ["zip": CJ.string(zip.base64EncodedString()), "installation": .string(key),
                   "hostCapabilities": HostCapability.capabilities(for: "0.8.2")]
        await #expect(throws: StorageError.self) { try await manage("install", old, f.owner) }
        let unchanged = await service.store.snapshot()
        #expect(unchanged.installed?[key]?.generation == record.generation)
        _ = try await manage("uninstall", ["installation": .string(key)], f.peer)
        let final = await service.store.snapshot()
        #expect(final.installed?[key] == nil)
        let retained = try #require(final.components.datasets[dataset.id])
        #expect(retained.manager == nil)
        #expect(retained.records["trips"]?.first?["id"] == .id(trip))
    }
}
#endif
