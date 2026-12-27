import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct RemoteProjectEditRouteTests {
    @Test func capabilityRequiresNegotiatedInventoryAndFollowsTheVerifiedSession() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let host = try await service.pair(code: service.host.createInvite(), name: "Same")
            let target = try await service.pair(code: service.host.createInvite(), name: "Same")
            let workspace = try #require(await service.store.snapshot().workspaceID)
            try await service.store.update { state in
                var board = DeviceBoard()
                board.host = host.deviceID
                var local = DeviceProfile(host.deviceID, alias: "", enabled: false)
                local.verifiedHost = true
                var resource = DeviceProfile(target.deviceID, alias: "", enabled: true)
                resource.access = DeviceAccess(managed: true)
                board.profiles = [local, resource]
                state.devices = board
            }
            func send(_ device: PairingResult, _ call: RemoteEditCall? = nil,
                      negotiated: Bool = true) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: device.token)
                if negotiated { headers.add(name: ProjectEditProtocol.header, value: ProjectEditProtocol.version) }
                let path = call == nil ? "/api/v1/project-edit-devices" : "/api/v1/project-edit-device"
                let bytes = try call.map { try AppJSON.encoder().encode($0) }
                let request = Request(application: app, method: call == nil ? .GET : .POST, url: URI(string: path),
                                      headers: headers, collectedBody: bytes.map { ByteBuffer(bytes: $0) },
                                      on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            func devices() async throws -> [UUID] {
                let response = try await send(host)
                #expect(response.status == .ok)
                #expect(response.headers.first(name: ProjectEditProtocol.header) == ProjectEditProtocol.version)
                #expect(response.headers.first(name: .cacheControl) == "no-store")
                return try AppJSON.decoder().decode([UUID].self, from: #require(response.body.data))
            }
            #expect(try await send(host, negotiated: false).status == .upgradeRequired)
            #expect(try await devices().isEmpty)
            let retired = UUID()
            let inventory = RemoteEditCall.inventory(workspace, [retired], [])
            #expect(try await send(target, inventory, negotiated: false).status == .upgradeRequired)
            #expect(try await send(target, .inventory(UUID(), [], [])).status == .forbidden)
            #expect(try await send(target, .inventory(workspace, [], [retired])).status == .badRequest)
            #expect(try await devices().isEmpty)
            let response = try await send(target, inventory)
            #expect(response.status == .ok)
            let reply = try AppJSON.decoder().decode(RemoteEditReply.self, from: #require(response.body.data))
            #expect(reply == .revoked([retired]))
            #expect(try await devices() == [target.deviceID])
            #expect(try await send(target, .deliver(UUID(), Data())).status == .conflict)
            _ = try await service.revoke(target.deviceID, deviceID: host.deviceID)
            #expect(try await send(target, inventory).status == .unauthorized)
            #expect(try await devices().isEmpty)
        }
    }
}
