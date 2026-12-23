import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleServiceAdapterTests {
    @Test func currentSessionNeedsAnUnlockedActiveConsole() {
        let state = AppleDesktopSession.state(onConsole:loggedIn:locked:displayAsleep:)
        #expect(state(true, true, false, false) == .interactive)
        #expect(state(true, true, true, false) == .locked)
        #expect(state(false, true, false, false) == .locked)
        #expect(state(true, true, false, true) == .locked)
        #expect(state(nil, nil, false, false) == .headless)
        #expect(state(true, false, false, false) == .headless)
    }

    @Test func requestsCannotOutliveTheirLease() async throws {
        let call = AppleInvocation(workspace: UUID(), origin: UUID(), host: nil, approver: nil,
                                   target: UUID(), area: UUID(), project: nil, component: "sample",
                                   installation: UUID(), binding: UUID(), generation: UUID(), resource: "",
                                   profile: "apple.dictionary", operation: "selectSource", input: .object([:]),
                                   mutation: false, authorization: true)
        let expired = AppleServiceRequest(invocation: call, expires: .distantPast) {
            Issue.record("Expired lease must not reach the server")
        }
        await #expect(throws: AppleFailure.timeout) { try await expired.check() }
        let revoked = AppleSourceRequest(invocation: call, actions: ["lookup"], expires: .distantFuture) {
            throw AppleFailure.revoked
        }
        await #expect(throws: AppleFailure.revoked) { try await revoked.check() }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await revoked.check()
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }
}
