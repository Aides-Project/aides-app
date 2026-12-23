import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ResourceChoiceRouteTests {
    @Test func onlyAuthenticatedParticipantsCanSeeThePendingTicket() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let client = try await f.service.pair(code: f.service.host.createInvite(), name: "Fixture client")
        let second = try await f.service.pair(code: f.service.host.createInvite(), name: "Other client")
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: f.service)
            func post(_ input: [String:CJ], as token: String) async throws -> Response {
                let body = ByteBuffer(bytes: try JSONEncoder().encode(input))
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: token)
                let request = Request(application: app, method: .POST, url: "/api/v1/resource-choices",
                                      headers: headers, collectedBody: body, on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            let start = try await f.projectChoice()
            #expect(try await post(start, as: Host.token()).status == .unauthorized)
            let response = try await post(start, as: client.token)
            #expect(response.status == .ok)
            #expect(response.headers.first(name: .cacheControl) == "no-store")
            let pending = try JSONDecoder().decode(CJ.self, from: #require(response.body.data))
            #expect(pending["requester"] == .id(client.deviceID))
            let query: [String:CJ] = ["op": .string("status"), "id": try #require(pending["id"])]
            #expect(try await post(query, as: client.token).status == .ok)
            #expect(try await post(query, as: second.token).status == .forbidden)
            let reject = query.merging(["op": CJ.string("reject")]) { _, new in new }
            #expect(try await post(reject, as: second.token).status == .forbidden)
            try await f.service.store.update { state in state.revokeResourceChoices(for: client.deviceID) }
            #expect(try await post(query, as: client.token).status == .conflict)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
