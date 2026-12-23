import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AuthorizationSessionTests {
    @Test func inviteOrRevocationCannotApplyAcrossSessionReplacement() throws {
        let first = ServerClient(endpoint: try ServerEndpoint("https://workspace.example.test"),
                                 credential: AccountCredential(token: "fixture", deviceID: UUID()),
                                 requests: ConnectionRequests(revoked: {}))
        #expect(first.belongsToSameLease(as: first))
        var reconnected = first
        reconnected.requests = ConnectionRequests(revoked: {})
        #expect(!first.belongsToSameLease(as: reconnected))
        var unpaired = first
        unpaired.requests = nil
        #expect(!unpaired.belongsToSameLease(as: unpaired))
        unpaired.requests = first.requests
        unpaired.credential = nil
        #expect(!first.belongsToSameLease(as: unpaired))
        let otherHost = ServerClient(endpoint: try ServerEndpoint("https://other.example.test"),
                                     credential: first.credential, requests: first.requests)
        #expect(!first.belongsToSameLease(as: otherHost))
    }
}
