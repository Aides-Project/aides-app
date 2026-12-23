import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AutomationAuthorizationTests {
    private func request(_ profile: String, operation: String, expires: Date = .distantFuture,
                         check: @escaping @Sendable () async throws -> Void) -> AppleSourceRequest {
        let call = AppleInvocation(workspace: UUID(), origin: UUID(), host: UUID(), approver: nil,
            target: UUID(), area: UUID(), project: nil, component: "fixture", installation: UUID(), binding: UUID(),
            generation: UUID(), resource: "", profile: profile, operation: "selectSource",
            input: .object(["actions": .array([.string(operation)])]), mutation: false, authorization: true)
        return AppleSourceRequest(invocation: call, actions: [operation], expires: expires, validate: check)
    }

    @Test func expiredOrRevokedSelectionStopsBeforeApplicationDiscovery() async {
        for target in [AutomationTarget.pages, .numbers, .keynote, .notes] {
            let action = target == .notes ? "list" : "inspect"
            let revoked = request(target.profile, operation: action) { throw AppleFailure.revoked }
            await #expect(throws: AppleFailure.revoked) {
                try await AppleAutomation.authorize(target, request: revoked)
            }
            let expired = request(target.profile, operation: action, expires: .distantPast) {
                Issue.record("An expired selection must not request a lease")
            }
            await #expect(throws: AppleFailure.timeout) {
                try await AppleAutomation.authorize(target, request: expired)
            }
        }
    }

    @Test func differentTargetOrUnrecognizedActionCannotPrompt() async {
        for (profile, action) in [("apple.pages", "inspect"), ("apple.numbers", "not-an-action")] {
            let wrong = request(profile, operation: action) {
                Issue.record("A different application must not reuse the source selection")
            }
            await #expect(throws: AppleFailure.unauthorized) {
                try await AppleAutomation.authorize(.numbers, request: wrong)
            }
        }
    }
}
