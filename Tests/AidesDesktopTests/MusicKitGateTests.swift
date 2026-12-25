import AidesCore
import MusicKit
import Testing
@testable import AidesDesktop

@MainActor
struct MusicKitGateTests {
    @MainActor private final class Candidate {
        var configured = true
        var status: MusicAuthorization.Status = .notDetermined
        var subscribed = true
        var cloud = true
        var revokeAt = ""
        var failAt = ""
        var error: Error = MusicTokenRequestError.unknown
        var trace = [String]()

        func step(_ name: String) throws {
            trace.append(name)
            if revokeAt == name { status = .denied }
            if failAt == name { throw error }
        }

        var gate: MusicKitGate {
            MusicKitGate(
                configured: { self.configured },
                status: { self.trace.append("status"); return self.status },
                request: { self.trace.append("request"); self.status = .authorized },
                library: { try self.step("library"); return (self.subscribed, self.cloud) },
                tokens: { .init(developer: { try self.step("developer"); return "synthetic-app" },
                                user: { developer in
                                    #expect(developer == "synthetic-app")
                                    try self.step("user")
                                    return "synthetic-user"
                                }) }
            )
        }
    }

    @Test func discoveryAndExecutionCannotPromptOrBypassSigning() async throws {
        let mac = Candidate()
        mac.configured = false
        #expect(mac.gate.access == .unavailable)
        await mac.gate.authorize()
        await #expect(throws: AppleFailure.unavailable) { try await mac.gate.credentials() }
        #expect(mac.trace.isEmpty)

        mac.configured = true
        for status in [MusicAuthorization.Status.denied, .restricted, .notDetermined] {
            mac.status = status
            if status != .notDetermined { await mac.gate.authorize() }
            await #expect(throws: AppleFailure.unauthorized) { try await mac.gate.credentials() }
        }
        #expect(mac.trace.allSatisfy { $0 == "status" })
        await mac.gate.authorize()
        await mac.gate.authorize()
        #expect(mac.gate.access == .authorized)
        #expect(mac.trace.filter { $0 == "request" }.count == 1)
        #expect(!mac.trace.contains("library"))
        let access = try await mac.gate.credentials()
        #expect(mac.trace.filter { $0 != "status" } == ["request", "library", "developer", "user"])
        #expect(!String(describing: access).contains("synthetic"))
    }

    @Test func checkSubscriptionAndSyncBeforeTokensAndRecheckAccessAfterEachStep() async {
        for stage in ["library", "developer", "user"] {
            let mac = Candidate()
            mac.status = .authorized
            mac.revokeAt = stage
            await #expect(throws: AppleFailure.revoked) { try await mac.gate.credentials() }
            #expect(mac.trace.filter { $0 != "status" }.last == stage)
        }
        for subscribed in [true, false] {
            let mac = Candidate()
            mac.status = .authorized
            mac.subscribed = subscribed
            mac.cloud = !subscribed
            await #expect(throws: AppleFailure.unavailable) { try await mac.gate.credentials() }
            #expect(mac.trace.filter { $0 != "status" } == ["library"])
        }
    }

    @Test func nativeRefusalsAreMappedWithoutProviderDetails() async {
        let cases: [(String, Error, AppleFailure)] = [
            ("library", MusicSubscription.Error.permissionDenied, .unauthorized),
            ("library", MusicSubscription.Error.privacyAcknowledgementRequired, .unauthorized),
            ("library", MusicSubscription.Error.unknown, .unavailable),
            ("developer", MusicTokenRequestError.developerTokenRequestFailed, .unavailable),
            ("user", MusicTokenRequestError.userTokenRevoked, .revoked),
            ("user", MusicTokenRequestError.userNotSignedIn, .unauthorized),
            ("user", MusicTokenRequestError.privacyAcknowledgementRequired, .unauthorized),
            ("user", MusicTokenRequestError.permissionDenied, .unauthorized),
            ("user", MusicTokenRequestError.userTokenRequestFailed, .unavailable)
        ]
        for (stage, error, expected) in cases {
            let mac = Candidate()
            mac.status = .authorized
            mac.failAt = stage
            mac.error = error
            await #expect(throws: expected) { try await mac.gate.credentials() }
            #expect(mac.trace.last == stage)
        }
        for malformed in ["", " ", "abc\r\nTest", "abc\0", String(repeating: "A", count: 32_769)] {
            #expect(!LibraryMusicAccess.valid(malformed))
        }
    }
}
