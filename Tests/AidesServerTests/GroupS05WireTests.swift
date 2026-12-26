import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS05WireTests {
    @Test func httpStatusAndEncoding() throws {
        let wire = MiroWire.get(["v2","boards","id"], [])
        func decode(_ code: Int, _ body: String = "{}", _ type: String = "application/json") throws -> CJ {
            try GroupS05.decode(ServiceResponse(status: code, headers: ["content-type":type,"retry-after":"10"],
                                               body: Data(body.utf8)), wire: wire)
        }
        for status in [401,403,404] { #expect(throws: ComponentAdapterError.denied) { try decode(status) } }
        for status in [429,503] { #expect(throws: MiroThrottle.self) { try decode(status) } }
        #expect(throws: ComponentAdapterError.invalid) { try decode(202) }
        #expect(throws: ComponentAdapterError.invalid) { try decode(200,"{}","text/html") }
        #expect(throws: ComponentAdapterError.invalid) { try decode(200,#"{"id":"1","id":"2"}"#) }
        #expect(try decode(200,#"{"data":[]}"#)["data"] == .array([]))
        let scope = try MiroFixture.scope()
        let endpoint = try ServiceEndpoint(official: MiroScope.origin)
        let url = try endpoint.url(segments: scope.path + ["items"], query: [.init(name: "cursor", value: "a+b=")])
        #expect(url.host == "api.miro.com" && url.path == "/v2/boards/uXjVOabc123=/items")
        #expect(url.absoluteString.contains("a%2Bb"))
    }

    @Test func cooldownIsPerGrant() async throws {
        let gate = MiroGate(), id = UUID(), now = ContinuousClock.Instant.now
        await gate.delay(id, seconds: 10, now: now)
        await #expect(throws: MiroThrottle.self) { try await gate.check(id, now: now) }
        try await gate.check(UUID(), now: now)
        try await gate.check(id, now: now + .seconds(10))
    }
}
