import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct NumbersAdapterTests {
    private func request(_ operation: String, profile: String = "apple.numbers", caller: String = "view",
                         input: ComponentJSON = .object([:]), approved: Bool = true,
                         validate: @escaping @Sendable () async throws -> Void = {}) -> AppleServiceRequest {
        let call = AppleInvocation(workspace: UUID(), origin: UUID(), host: UUID(), approver: approved ? UUID() : nil,
                                   target: UUID(), area: UUID(), project: nil, component: "synthetic", installation: UUID(),
                                   binding: UUID(), generation: UUID(), resource: "test", profile: profile,
                                   operation: operation, input: input, mutation: true, caller: caller)
        return AppleServiceRequest(invocation: call, expires: .now.addingTimeInterval(10), validate: validate)
    }

    @Test func noLaunchOnInvalidOrUnapprovedInput() async throws {
        let adapter = AppleNumbersAdapter()
        #expect(adapter.profile == "apple.numbers")
        for invalid in [request("templates", caller: "script"), request("open", caller: "agent"),
                        request("inspect", profile: "apple.pages"), request("templates", approved: false)] {
            await #expect(throws: AppleFailure.unauthorized) { try await adapter.execute(invalid) }
        }
        let revoked = request("templates") { throw AppleFailure.revoked }
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(revoked) }
        let incomplete = request("inspect", input: .object(["sheet": .string("Name")]))
        await #expect(throws: AppleFailure.invalid) { try await adapter.execute(incomplete) }
    }
}
