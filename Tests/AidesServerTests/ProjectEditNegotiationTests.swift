import AidesCore
import Testing
import Vapor
@testable import AidesServer

struct ProjectEditNegotiationTests {
    @Test func independentRequestCapability() async throws {
        let app = try await Application.make(.testing)
        do {
            for versions in [[], ["1"], ["1", "1"], ["1", "2"], ["2"], ["1, 1"]] {
                var headers = HTTPHeaders()
                if versions.isEmpty {
                    headers.add(name: ChatPresentationProtocol.header, value: ChatPresentationProtocol.version)
                    headers.add(name: ChatPresentationProtocol.turnHeader, value: ChatPresentationProtocol.turnVersion)
                }
                for version in versions { headers.add(name: ProjectEditProtocol.header, value: version) }
                let request = Request(application: app, method: .POST, url: "/api/v1/project-edit-device", headers: headers,
                                      collectedBody: ByteBuffer(), on: app.eventLoopGroup.next())
                let supported = versions == [ProjectEditProtocol.version]
                let response = try await ChatProjection.withRequest(request) {
                    #expect(ChatProjection.projectEditEnabled == supported)
                    return Response(status: .ok)
                }
                #expect(response.headers[ProjectEditProtocol.header] == (supported ? versions : []))
                #expect(!ChatProjection.projectEditEnabled)
            }
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
