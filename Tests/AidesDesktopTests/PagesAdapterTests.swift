import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct PagesAdapterTests {
    private func invocation(_ operation: String, caller: String = "view", approved: Bool = true,
                            resource: String = "selected", input: ComponentJSON = .object([:])) -> AppleInvocation {
        let selecting = operation == "selectSource"
        return AppleInvocation(workspace: UUID(), origin: UUID(), host: nil, approver: approved ? UUID() : nil,
                               target: UUID(), area: UUID(), project: nil, component: "documents",
                               installation: UUID(), binding: UUID(), generation: UUID(), resource: resource,
                               profile: "apple.pages", operation: operation, input: input, mutation: !selecting,
                               authorization: selecting, caller: caller)
    }

    @Test func rejectsMissingGrantsBeforeAutomation() async throws {
        let adapter = ApplePagesAdapter()
        for call in [invocation("open", caller: "agent"), invocation("inspect", approved: false),
                     invocation("templates", resource: ""), invocation("open", input: .object(["path": .string("x")]))] {
            let request = AppleServiceRequest(invocation: call, expires: .now.addingTimeInterval(60), validate: {})
            await #expect(throws: AppleFailure.unauthorized) { try await adapter.execute(request) }
        }
    }

    @Test func needsInspectionForSourceActionsAndLiveLeaseForSelection() async throws {
        let adapter = ApplePagesAdapter()
        let call = invocation("selectSource", approved: false, resource: "")
        let invalid = AppleSourceRequest(invocation: call, actions: ["savecopy"], expires: .now.addingTimeInterval(60),
                                         validate: {})
        await #expect(throws: AppleFailure.unauthorized) { try await adapter.selectSource(invalid) }
        let revoked = AppleSourceRequest(invocation: call, actions: ["inspect"], expires: .now.addingTimeInterval(60),
                                         validate: { throw AppleFailure.revoked })
        await #expect(throws: AppleFailure.revoked) { try await adapter.selectSource(revoked) }
    }

    @Test func handlesLockedOrExpiredTargetAndInvalidFormatBeforeIO() async throws {
        let adapter = ApplePagesAdapter()
        let call = invocation("export", input: .object(["version": .string("v"), "format": .string("word"),
                                                        "name": .string("test.epub")]))
        let expired = AppleServiceRequest(invocation: call, expires: .distantPast, validate: {})
        await #expect(throws: AppleFailure.timeout) { try await adapter.execute(expired) }
        let locked = AppleServiceRequest(invocation: call, expires: .now.addingTimeInterval(30),
                                         validate: { throw AppleFailure.locked })
        await #expect(throws: AppleFailure.locked) { try await adapter.execute(locked) }
        let invalid = AppleServiceRequest(invocation: call, expires: .now.addingTimeInterval(30), validate: {})
        await #expect(throws: AppleFailure.invalid) { try await adapter.execute(invalid) }
    }
}
