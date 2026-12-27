import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
private final class RemovalFixture {
    let workspace = UUID()
    let area = Area(name: "Design", icon: .book, sortOrder: 0)
    let other = UUID()
    let device = UUID()
    let installation = UUID().uuidString
    var generation = UUID().uuidString
    let binding = UUID().uuidString
    var joined = true
    var revision = 9
    var lostReply = false
    var writes = [ComponentClient.Payload]()

    var host: ComponentUpdateHost {
        ComponentUpdateHost(workspace: workspace, device: device, address: "fixture", reset: 3)
    }

    func directory(project: UUID? = nil) async -> ComponentClient {
        let client = ComponentClient(area: area.id, project: project) { [self] payload in
            if payload["action"] == .string("catalog") {
                let areas = joined ? [area.id, other] : [other]
                let item: ComponentJSON = .object([
                    "id": .string(installation), "generation": .string(generation),
                    "manifest": .object(["name": .string("Mail")]), "invalid": .bool(true),
                    "memberAreas": .array(areas.map { .string($0.uuidString) }),
                    "connectors": .object(["mail": .object(["operations": .array([
                        .object(["id": .string("read"), "name": .string("Read messages")]),
                        .object(["id": .string("send"), "name": .string("Send messages")])
                    ])])])
                ])
                let grant: ComponentJSON = .object(["id": .string(binding), "installation": .string(installation),
                                                    "area": .string(area.id.uuidString), "entry": .string("mail"),
                                                    "name": .string("Fixture inbox"), "operations": .array([.string("read")])])
                return .object([
                    "revision": .number(Double(revision)), "workspaceID": .string(workspace.uuidString),
                    "memberships": .bool(true), "areaEnabled": .bool(false), "installations": .array([item]),
                    "bindings": .array(joined ? [grant] : []),
                    "rules": .array([.object(["binding": .string(binding), "name": .string("Morning digest")]),
                                     .object(["binding": .string("other"), "name": .string("Other rule")])])
                ])
            }
            writes.append(payload)
            guard payload["action"] == .string("leave"), payload["area"] == .string(area.id.uuidString),
                  payload["workspaceID"] == .string(workspace.uuidString), payload["installation"] == .string(installation),
                  payload["generation"] == .string(generation), payload["revision"] == .number(Double(revision)) else {
                throw ServerError.invalidResponse
            }
            revision += 1
            joined = false
            if lostReply { throw ServerError.invalidResponse }
            return .object([:])
        }
        await client.refresh()
        return client
    }

    func review(_ client: ComponentClient) throws -> AreaComponentRemoval {
        let item = try #require(client.members.first)
        return try #require(AreaComponentRemoval(client: client, area: area, item: item, host: host, hostName: "Test Mac"))
    }
}

@MainActor struct AreaComponentRemovalTests {
    @Test func pausedBrokenMemberOnlyLeavesSelectedAreaAfterConfirmation() async throws {
        let f = RemovalFixture()
        let client = await f.directory()
        let request = try f.review(client)
        #expect(request.summary.contains("Design"))
        #expect(request.summary.contains("Mail"))
        #expect(request.summary.contains("Test Mac"))
        #expect(request.summary.contains("Fixture inbox"))
        #expect(request.summary.contains("Read messages"))
        #expect(!request.summary.contains("Send messages"))
        #expect(request.summary.contains("Morning digest"))
        #expect(!request.summary.contains("Other rule"))
        #expect(AreaComponentRemoval.label(area: f.area.name).contains("Design"))
        #expect(!request.summary.contains("·"))
        #expect(f.writes.isEmpty)
        try await request.perform(client: client, area: f.area, host: f.host)
        #expect(client.members.isEmpty)
        #expect(client.installations.first?.strings("memberAreas") == [f.other.uuidString])
        await #expect(throws: (any Error).self) { try await request.perform(client: client, area: f.area, host: f.host) }
        #expect(f.writes.count == 1)
    }

    @Test func projectOtherLeaseRenamedAreaAndReplacementNeverReceiveLeave() async throws {
        let f = RemovalFixture()
        let client = await f.directory()
        let request = try f.review(client)
        let project = await f.directory(project: UUID())
        #expect(AreaComponentRemoval(client: project, area: f.area, item: request.item, host: f.host, hostName: nil) == nil)
        var renamed = f.area
        renamed.name = "Different"
        let changed = ComponentUpdateHost(workspace: f.workspace, device: f.device, address: "fixture", reset: 3, connection: 1)
        await #expect(throws: (any Error).self) { try await request.perform(client: client, area: renamed, host: f.host) }
        await #expect(throws: (any Error).self) { try await request.perform(client: client, area: f.area, host: changed) }
        await #expect(throws: (any Error).self) { try await request.perform(client: client, area: nil, host: f.host) }
        f.generation = UUID().uuidString
        await client.refresh(force: true)
        await #expect(throws: (any Error).self) { try await request.perform(client: client, area: f.area, host: f.host) }
        let replacement = try f.review(client)
        client.invalidate()
        await client.refresh()
        await #expect(throws: (any Error).self) { try await replacement.perform(client: client, area: f.area, host: f.host) }
        #expect(f.writes.isEmpty)
    }

    @Test func lostReplyReadsBackWithoutRepeatingTheWrite() async throws {
        let f = RemovalFixture()
        f.lostReply = true
        let client = await f.directory()
        let request = try f.review(client)
        await #expect(throws: (any Error).self) { try await request.perform(client: client, area: f.area, host: f.host) }
        #expect(f.writes.count == 1)
        #expect(client.members.isEmpty)
    }
}
