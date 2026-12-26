import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct DatasetSharingTests {
    @Test func retiredIndexIsEmptyAndAllOtherRequestsFailWithoutWriting() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
        let service = try await AidesService(host: host)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        let source = Area(name: "Source", icon: .folder, sortOrder: 0)
        let target = Area(name: "Target", icon: .book, sortOrder: 1)
        let owner = PairedDevice(name: "Owner"), peer = PairedDevice(name: "Peer")
        let share = UUID(), dataset = UUID()
        try await service.store.update { state in
            state.app.devices += [owner, peer]
            state.app.areas += [source, target]
            state.contextRevision = 17
            state.legacy.fields["components.shares"] = .array([
                .string(share.uuidString), .object(["fields": .array([.string("private-name")])])
            ])
        }
        let before = await service.store.snapshot()
        let workspace = try #require(before.workspaceID)
        func submit(_ action: String, _ area: UUID, _ extra: [String:CJ], _ device: UUID) async throws -> CJ {
            var payload = extra
            payload["area"] = .id(area)
            payload["action"] = .string(action)
            return try await gateway.manage(.object(payload), device: device, service: service)
        }
        let expected = CJ.object(["available": .array([]), "incoming": .array([]),
                                  "outgoing": .array([]), "revision": .int(17)])
        #expect(try await submit("shares", target.id, [:], peer.id) == expected)
        #expect(try await submit("shares", source.id, ["workspaceID": .id(workspace)], owner.id) == expected)

        func rejected(_ action: String, _ area: UUID, _ extra: [String:CJ], _ device: UUID,
                      _ status: HTTPResponseStatus) async throws {
            do {
                _ = try await submit(action, area, extra, device)
                Issue.record("A retired or unauthorized sharing operation succeeded")
            } catch let error as Abort {
                #expect(error.status == status)
                if status == .gone { #expect(error.reason.contains("retired")) }
            }
        }
        let grant: [String:CJ] = ["target": .id(target.id), "dataset": .id(dataset), "fields": .array([.string("amount")]),
                                  "duration": .int(3600), "collection": .string("rows"), "revision": .int(17)]
        try await rejected("share", source.id, grant, owner.id, .gone)
        try await rejected("shares", target.id, ["share": .id(share), "offset": .int(0)], peer.id, .gone)
        try await rejected("shares", target.id, ["share": .id(UUID())], peer.id, .gone)
        try await rejected("unshare", source.id, ["share": .id(share), "revision": .int(16)], owner.id, .gone)
        try await rejected("shares", source.id, ["offset": .int(1)], peer.id, .badRequest)
        for action in ["shares", "share", "unshare"] {
            try await rejected(action, source.id, [:], UUID(), .unauthorized)
            try await rejected(action, source.id, ["workspaceID": .id(UUID())], peer.id, .conflict)
            try await rejected(action, source.id, ["project": .id(UUID())], peer.id, .forbidden)
            try await rejected(action, UUID(), [:], owner.id, .notFound)
        }
        let after = await service.store.snapshot()
        #expect(after.contextRevision == before.contextRevision && after.app.revision == before.app.revision)
        #expect(after.components.shares == nil)
        #expect(!String(decoding: try AppJSON.encoder().encode(after.chatState(for: peer.id)), as: UTF8.self)
            .contains("private-name"))
    }
}
