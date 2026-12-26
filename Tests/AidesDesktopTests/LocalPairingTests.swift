import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct LocalPairingTests {
    private let identity = WorkspaceIdentity(id: UUID(), path: "/fixture/Studio", volume: 1, directory: 2, database: 3)
    private let original = AccountCredential(token: "old", deviceID: UUID())
    private let replacement = AccountCredential(token: "new", deviceID: UUID())

    @Test(arguments: ["revoked", "missing", "corrupt", "wrong device"])
    func retryNeverEnrollsAnExistingWorkspace(_ scenario: String) async throws {
        var enrollments = 0
        var reconnects = 0
        for _ in 0..<3 {
            do {
                _ = try await LocalPairing.reconnect.open(identity: identity, expectedDevice: original.deviceID, read: {
                    switch scenario {
                    case "missing": return nil
                    case "corrupt": return try JSONDecoder().decode(AccountCredential.self, from: Data())
                    case "wrong device": return replacement
                    default: return original
                    }
                }, reconnect: { _ -> String in
                    reconnects += 1
                    throw ServerError.response(status: 401, message: "Revoked")
                }, enroll: {
                    enrollments += 1
                    return (replacement, "created")
                })
                Issue.record("Unexpected identity after retry")
            } catch ConnectionChangeError.authorizationRevoked(local: true) { }
        }
        #expect(enrollments == 0)
        #expect(reconnects == (scenario == "revoked" ? 3 : 0))
    }

    @Test func validLegacyOrRetainedCredentialsWorkWithoutPairing() async throws {
        for expected in [nil, original.deviceID] {
            for attempt in [LocalPairing.reconnect, .ownerConfirmed(identity)] {
                let (used, snapshot) = try await attempt.open(identity: identity, expectedDevice: expected,
                    read: { original }, reconnect: { $0.token }, enroll: {
                        Issue.record("A valid credential must never be replaced")
                        return (replacement, "new")
                    })
                #expect(used.deviceID == original.deviceID)
                #expect(snapshot == original.token)
            }
        }
    }

    @Test func firstRunAndExplicitRecoveryAreBoundToTheExactReviewedDatabase() async throws {
        let changed = WorkspaceIdentity(id: identity.id, path: identity.path, volume: identity.volume,
                                        directory: identity.directory, database: identity.database + 1)
        for attempt in [LocalPairing.firstCreation(identity), .ownerConfirmed(identity)] {
            var enrollments = 0
            for target in [changed, identity] {
                do {
                    let (used, _) = try await attempt.open(identity: target, expectedDevice: nil, read: { nil },
                        reconnect: { _ in "reconnected" }, enroll: {
                            enrollments += 1
                            return (replacement, "created")
                        })
                    #expect(target == identity)
                    #expect(used.deviceID != original.deviceID)
                } catch ConnectionChangeError.workspaceChanged {
                    #expect(target == changed)
                }
            }
            #expect(enrollments == 1)
        }
    }

    @Test func onlyInvalidPairingAllowsOwnerRecovery() async throws {
        let confirmed = LocalPairing.ownerConfirmed(identity)
        var enrollments = 0
        for status in [401, 403, 500] {
            do {
                let (used, _) = try await confirmed.open(identity: identity, expectedDevice: original.deviceID, read: {
                    original
                }, reconnect: { _ -> String in
                    throw ServerError.response(status: status, message: "Server rejected request")
                }, enroll: {
                    enrollments += 1
                    return (replacement, "new")
                })
                #expect(status == 401 && used.deviceID == replacement.deviceID)
            } catch ServerError.response(let returned, _) {
                #expect(status != 401 && returned == status)
            }
        }
        #expect(enrollments == 1)
    }

    @Test func recoveryExplanationRulesOutSilentRetryInBothLanguages() {
        let message = ConnectionChangeError.authorizationRevoked(local: true).localizedDescription
        #expect(L10n.error(message, language: .english).contains("Retry only checks"))
        #expect(L10n.error(message, language: .simplifiedChinese).contains("仅检查"))
        #expect(L10n.error("Recover access…", language: .simplifiedChinese) == "恢复访问…")
    }
}
