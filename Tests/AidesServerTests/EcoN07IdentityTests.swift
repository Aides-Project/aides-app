import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN07IdentityTests {
    private let org = "00000000-0000-4000-8000-000000000001"
    private let user = "00000000-0000-4000-8000-000000000002"
    private let team = "00000000-0000-4000-8000-000000000003"

    @Test func userActorAndTenant() throws {
        func data(_ app: Bool) -> CJ {
            .object(["viewer": .object(["organization": .object(["id": .string(org)]),
                "id": .string(user), "active": .bool(true), "app": .bool(app)])])
        }
        let subject = try LinearScope.subject(data(false))
        #expect(subject == org + "/" + user)
        #expect(throws: ComponentAdapterError.denied) { try LinearScope.subject(data(true)) }
        let resource = org + "/" + team
        #expect(throws: ComponentAdapterError.denied) {
            try LinearScope(subject: subject, selector: user + "/" + team, input: .object([:]), writing: false)
        }
        #expect(throws: ComponentAdapterError.denied) {
            try LinearScope(subject: subject, selector: resource, input: .object([:]), writing: true)
        }
    }

    @Test func partialAndThrottled() throws {
        func response(_ text: String, _ status: Int = 200) -> ServiceResponse {
            .init(status: status, headers: ["content-type":"application/json"], body: Data(text.utf8))
        }
        #expect(throws: ComponentAdapterError.failed) {
            try EcoN07.data(response(#"{"data":{"issueCreate":{"success":true}},"errors":[{"message":"partial"}]}"#))
        }
        #expect(throws: ComponentAdapterError.limit) {
            try EcoN07.data(response(#"{"errors":[{"extensions":{"code":"RATELIMITED"}}]}"#, 400))
        }
        #expect(throws: ComponentAdapterError.denied) { try EcoN07.data(response("{}", 401)) }
        #expect(throws: ComponentAdapterError.denied) { try EcoN07.data(response("{}", 403)) }
        #expect(throws: ComponentAdapterError.limit) { try EcoN07.data(response("{}", 429)) }
        #expect(throws: ComponentAdapterError.unavailable) { try EcoN07.data(response("{}", 503)) }
    }
}
