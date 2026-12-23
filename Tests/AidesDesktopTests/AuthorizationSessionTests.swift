import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AuthorizationSessionTests {
    @Test func onlyCallerRevocationInvalidatesTheConnection() async throws {
        let reason = "A participating device was revoked."
        #expect(L10n.error(reason, language: .english) == reason)
        #expect(L10n.error(reason, language: .simplifiedChinese) != reason)
        var revocations = 0
        let lease = ConnectionRequests { revocations += 1 }
        for status in [403, 409] {
            do {
                try await lease.run { () -> Void in throw ServerError.response(status: status, message: reason) }
                Issue.record("Expected a rejected operation")
            } catch ServerError.response(let actual, _) {
                #expect(actual == status)
            }
            #expect(try await lease.run { true })
            #expect(revocations == 0)
        }
        do {
            try await lease.run { () -> Void in throw ServerError.response(status: 401, message: "") }
            Issue.record("A revoked session remained active")
        } catch is CancellationError {}
        #expect(revocations == 1)
        do {
            try await lease.run { () -> Void in
                Issue.record("A revoked session sent another request")
            }
            Issue.record("A revoked session accepted another request")
        } catch is CancellationError {}
        #expect(revocations == 1)
    }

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
