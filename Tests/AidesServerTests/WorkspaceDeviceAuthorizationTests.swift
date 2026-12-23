import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

// The original lifecycle fixtures revoke their own pairing directly. Keep that
// convenience out of the server, whose API always requires the acting device.
extension AidesService {
    func revoke(_ id: UUID) async throws -> AppState {
        try await revoke(id, deviceID: id)
    }
}

struct WorkspaceDeviceAuthorizationTests {
    private func service(at root: URL) async throws -> AidesService {
        try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": root.path]))
    }

    @Test func invitationsAreSingleUseBoundToIssuerAndWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await service(at: root)
        let a = try await server.pair(code: server.host.createInvite(), name: "A")
        let code = try await server.createInvite(deviceID: a.deviceID).code
        let b = try await server.pair(code: code, name: "B")
        await #expect(throws: Abort.self) { try await server.pair(code: code, name: "Replay") }
        let foreign = try server.host.createInvite(issuer: .init(workspace: UUID(), device: a.deviceID))
        await #expect(throws: Abort.self) { try await server.pair(code: foreign, name: "Foreign") }

        // Before issuer binding, a network invitation and a local bootstrap
        // invitation had identical date-only records. Neither can be trusted.
        let old = try server.host.createInvite()
        let file = server.host.directory.appending(path: "invites/" + Host.digest(old))
        try AppJSON.encoder().encode(Date.now.addingTimeInterval(60)).write(to: file)
        await #expect(throws: Abort.self) { try await server.pair(code: old, name: "Old") }
        let expired = Host.Invitation(expiresAt: .distantPast, issuer: nil)
        try AppJSON.encoder().encode(expired).write(to: file)
        await #expect(throws: Abort.self) { try await server.pair(code: old, name: "Expired") }

        let bCode = try await server.createInvite(deviceID: b.deviceID).code
        let c = try await server.pair(code: bCode, name: "C")
        let pending = try await server.createInvite(deviceID: b.deviceID).code
        let independent = try await server.createInvite(deviceID: a.deviceID).code
        _ = try await server.revoke(b.deviceID, deviceID: c.deviceID)
        await #expect(throws: Abort.self) { try await server.createInvite(deviceID: b.deviceID) }
        await #expect(throws: Abort.self) { try await server.revoke(c.deviceID, deviceID: b.deviceID) }
        let reopened = try await service(at: root)
        let next = try await reopened.pair(code: independent, name: "B")
        #expect(next.deviceID != b.deviceID)
        await #expect(throws: Abort.self) { try await reopened.pair(code: pending, name: "Late") }
        let snapshot = await reopened.store.snapshot()
        #expect(snapshot.app.devices.map(\.id) == [a.deviceID, c.deviceID, next.deviceID])
        #expect(!snapshot.tokenOwners.values.contains(b.deviceID))
        let response = try await reopened.revoke(next.deviceID, deviceID: next.deviceID)
        #expect(response.devices.isEmpty && response.chats.isEmpty)
        #expect(await reopened.store.snapshot().app.devices.count == 2)
    }

    @Test func authenticatedRoutesRejectRevokedForeignAndOrphanedCredentials() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await service(at: root.appending(path: "first"))
        let other = try await service(at: root.appending(path: "second"))
        let a = try await server.pair(code: server.host.createInvite(), name: "A")
        let b = try await server.pair(code: server.host.createInvite(), name: "B")
        let foreign = try await other.pair(code: other.host.createInvite(), name: "A")
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: server)
            func call(_ path: String, as user: PairingResult, method: HTTPMethod = .POST,
                      payload: CJ = .object([:])) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: user.token)
                let request = Request(application: app, method: method, url: URI(string: "/api/v1/" + path),
                                      headers: headers, collectedBody: ByteBuffer(bytes: try JSONEncoder().encode(payload)),
                                      on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            #expect(try await call("pair/invites", as: foreign).status == .unauthorized)
            let invitation = try await call("pair/invites", as: b, payload: .object(["deviceID": .id(a.deviceID)]))
            #expect(invitation.status == .ok)
            let bytes = try #require(invitation.body.data)
            let fields = try AppJSON.decoder().decode([String: String].self, from: bytes)
            let pending = try #require(fields["code"])
            let endpoint = "devices/" + b.deviceID.uuidString
            #expect(try await call(endpoint, as: foreign, method: .DELETE).status == .unauthorized)
            #expect(try await call(endpoint, as: a, method: .DELETE).status == .ok)
            await #expect(throws: Abort.self) { try await server.pair(code: pending, name: "Late") }
            #expect(try await call("pair/invites", as: b).status == .unauthorized)
            // Even a stale token index must not authenticate an absent device.
            try await server.store.update { $0.tokenOwners[Host.digest(b.token)] = b.deviceID }
            #expect(try await call("pair/invites", as: b).status == .unauthorized)
            #expect(try await call("pair/invites", as: a).status == .ok)
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }
}
