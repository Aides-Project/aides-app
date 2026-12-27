import AidesCore
import Testing
import Vapor
@testable import AidesServer

struct ChatTurnProtocolTests {
    @Test func additiveVersionRequiresBothOffersOnEachRequest() async throws {
        let app = try await Application.make(.testing)
        do {
            for (base, turn) in [(["1"], ["1"]), (["1"], []), ([], ["1"]), (["2"], ["1"]),
                                 (["1", "1"], ["1"]), (["1"], ["1", "1"]), (["1"], ["2"]), (["1"], ["1"])] {
                var headers = HTTPHeaders()
                for version in base { headers.add(name: ChatPresentationProtocol.header, value: version) }
                for version in turn { headers.add(name: ChatPresentationProtocol.turnHeader, value: version) }
                let request = Request(application: app, method: .GET, url: "/", headers: headers,
                                      collectedBody: ByteBuffer(), on: app.eventLoopGroup.next())
                let enabled = ChatProjection.available && base == ["1"]
                let expected = enabled && turn == ["1"]
                let response = try await ChatProjection.withRequest(request) {
                    #expect(ChatProjection.enabled == enabled)
                    #expect(ChatProjection.turnEnabled == expected)
                    return Response(status: .ok)
                }
                #expect(response.headers[ChatPresentationProtocol.header] == (enabled ? ["1"] : []))
                #expect(response.headers[ChatPresentationProtocol.turnHeader] == (expected ? ["1"] : []))
                #expect(!ChatProjection.turnEnabled)
            }
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
