import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ProjectEditResultRouteTests {
    private func routes(_ f: OperationFixture, run: UUID, body: (Client) async throws -> Void) async throws {
        let peer = try await f.service.pair(code: f.service.host.createInvite(), name: "Third")
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: f.service)
            try await body(.init(app: app, device: peer.deviceID, token: peer.token, run: run))
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private struct Client: Sendable {
        let app: Application
        let device: UUID
        let token: String
        let run: UUID

        func send(_ suffix: String = "", data: Data? = nil, version: String? = ProjectEditProtocol.version) async throws
            -> Response {
            var headers = HTTPHeaders()
            headers.bearerAuthorization = .init(token: token)
            if let version { headers.add(name: ProjectEditProtocol.header, value: version) }
            let path = "/api/v1/tasks/\(run)/edit-results" + suffix
            let request = Request(application: app, method: data == nil ? .GET : .POST, url: .init(string: path),
                                  headers: headers, collectedBody: data.map { ByteBuffer(bytes: $0) },
                                  on: app.eventLoopGroup.next())
            return try await app.responder.current.respond(to: request).get()
        }

        func summary(_ suffix: String = "", data: Data? = nil) async throws -> ProjectEditResults {
            let response = try await send(suffix, data: data)
            try #require(response.status == .ok)
            #expect(response.headers.first(name: ProjectEditProtocol.header) == ProjectEditProtocol.version)
            #expect(response.headers.first(name: .cacheControl) == "no-store")
            let bytes = try #require(response.body.data)
            let wire = String(decoding: bytes, as: UTF8.self)
            for hidden in ["recovery", "beforeDigest", "afterDigest", "Project/", "body-secret"] {
                #expect(!wire.contains(hidden))
            }
            return try AppJSON.decoder().decode(ProjectEditResults.self, from: bytes)
        }
    }

    @Test func authorizedPeersGetOnlyScopedMetadataAndRevisionBoundPages() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, prompt: "Create daily.md")
        let contents = "body-secret\r\nlast"
        _ = try await tool.execute([tool.edit("daily.md", contents, new: true)])
        let run = tool.claim.run.id
        try await routes(f, run: run) { client in
            #expect(try await client.send(version: nil).status == .upgradeRequired)
            #expect(try await client.send(version: "0").status == .upgradeRequired)
            let summary = try await client.summary()
            let file = try #require(summary.files.first)
            #expect(summary.target == f.owner && summary.project == f.project.id)
            #expect(file.name == "daily.md" && file.status == .verified && file.added == 2)
            let path = "/\(summary.revision)/\(file.id)/0"
            let response = try await client.send(path)
            let page = try AppJSON.decoder().decode(ProjectEditPage.self, from: #require(response.body.data))
            #expect(page.next == nil && page.rows.map(\.text) == ["body-secret", "last"])
            #expect(page.rows.map(\.ending) == ["CRLF", ""])
            #expect(try await client.send("/\(summary.revision + 1)/\(file.id)/0").status == .conflict)
            #expect(try await client.send("/\(summary.revision)/\(UUID())/0").status == .notFound)
            let grant = tool.grant
            _ = try await f.service.setProjectEditFolder(grant.project, change: .init(
                area: grant.area, target: grant.grantor, previous: grant.binding.revision,
                ticket: nil, access: nil, remove: true), device: f.peer)
            #expect(try await client.send(path).status == .forbidden)
            #expect(try await client.send().status == .forbidden)
            _ = try await f.service.revoke(client.device, deviceID: f.owner)
            #expect(try await client.send(path).status == .unauthorized)
        }
    }
}
