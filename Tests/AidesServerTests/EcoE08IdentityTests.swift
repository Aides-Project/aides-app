import Foundation
import Testing
@testable import AidesServer

struct EcoE08IdentityTests {
    private let me = "https://api.track.toggl.com/api/v9/me"
    private func extract(_ json: String, method: String = "GET", suffix: String = "") throws -> ServiceResponse {
        try TogglIdentity.project(ServiceResponse(status: 200, headers: ["etag": "private"], body: Data(json.utf8)),
                                  method: method, destination: me + suffix, subject: "42")
    }

    @Test func onlyTheExpectedPrincipalSurvives() throws {
        let source = #"{"id":42,"api_token":"synthetic","email":"private@example.invalid"}"#
        let reply = try extract(source)
        #expect(reply.headers.isEmpty)
        #expect(reply.body == Data(#"{"id":42}"#.utf8))
        for invalid in [#"{"id":43}"#, #"{"id":"42"}"#, #"{"id":true}"#, "null", "{}"] {
            #expect(throws: ComponentAdapterError.denied) { try extract(invalid) }
        }
        #expect(throws: ComponentAdapterError.denied) { try extract(source, method: "POST") }
        #expect(throws: ComponentAdapterError.denied) { try extract(source, suffix: "?with_related_data=true") }
        #expect(throws: ComponentAdapterError.denied) { try extract(source, suffix: "/time_entries") }
    }
}
