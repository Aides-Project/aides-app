import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct HomeResearchGateTests {
    /// Start with a real project grant in the isolated fixture. Even there,
    /// a reviewed research question must never acquire an operation scope.
    @Test func onlyOnePlainQuestionCanUseTheResearchClaim() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = try await SubscriptionBudgetTests.subscriptionHost(fixture.service.host) { "" }
        let model = try await SubscriptionBudgetTests.authorize(service, device: fixture.owner)
        let connection = try #require(model.connectionID)
        _ = try await service.enableCloudConnection(connection, deviceID: fixture.owner)
        let home = try await service.homeSnapshot(fixture.owner)
        let proposal = HomeResearchProposal(workspaceID: home.workspaceID, requestID: UUID(),
            chatID: fixture.chat.id, modelID: model.id, question: "Compare the two costs, 25 and 48.")
        let review = try await service.researchPreview(proposal, device: fixture.owner)
        let summary = try await service.researchConfirm(review, device: fixture.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let state = await service.store.snapshot()
        let pin = try #require(state.context.requests[summary.id])
        #expect(claim.isHomeResearch && claim.run.id == summary.id)
        #expect(pin.followUpModes(in: state)?.isEmpty == true)
        #expect(throws: StorageError.self) { try Policy().scope(for: pin, in: state) }
        let original = try state.homeResearchPlan(claim, model: model)
        let registry = ComponentRegistry(workspace: service.host.directory)
        func policy(_ input: ModelContext) -> DispatchPolicy {
            let plan = ContextPlan(purpose: .reply, input: input, trace: original.trace,
                                   dependencies: original.dependencies)
            return DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        }
        try policy(original.input).validate(state)
        let changed = try original.input.appendingInstructions("Include the project notes.")
        let history = ModelContext(applicationInstructions: original.input.applicationInstructions,
            history: [.init(role: .assistant, text: "Earlier report.")], currentMessage: original.input.currentMessage)
        let question = ModelContext(applicationInstructions: original.input.applicationInstructions,
            currentMessage: .init(role: .user, text: "Do something else.", sourceMessageID: pin.origin))
        for input in [changed, history, question] {
            #expect(throws: ApprovalExpired.self) { try policy(input).validate(state) }
        }
        var altered = state
        altered.context.requests[summary.id]?.homeResearch = nil
        #expect(throws: (any Error).self) { try policy(original.input).validate(altered) }

        // Interrupt the provider just after dispatch. Neither a second
        // reservation nor the ordinary retry endpoint may reuse approval.
        let first = UUID()
        try await service.store.update { live in
            try live.reserveCall(first, for: claim, purpose: .reply, modelID: model.id)
            live.context.calls[first]?.dispatchedAt = .now
        }
        var dispatched = await service.store.snapshot()
        for purpose: ContextPurpose in [.reply, .lookup, .review, .title, .extraction, .summary] {
            #expect(throws: ObsoleteAttempt.self) {
                try dispatched.reserveCall(UUID(), for: claim, purpose: purpose, modelID: model.id)
            }
        }
        let late = CallResult(id: first, output: .init(text: "Late report", inputTokens: 11, outputTokens: 2))
        for scope in pin.scope.path {
            var interrupted = dispatched
            for enabled in [false, true] {
                try interrupted.editMemory(.init(interrupted.contextRevision ?? 0, .automatic(scope, enabled)),
                                           device: fixture.peer)
                #expect(throws: (any Error).self) {
                    try interrupted.completeReply(claim, model: model, result: late, trace: original.trace)
                }
            }
            #expect(interrupted.context.calls[first]?.receivedAt == nil)
        }
        try await service.store.update { live in
            try live.stopReply(claim, status: .waiting, reason: "Synthetic interruption")
        }
        await #expect(throws: (any Error).self) {
            try await service.resumeTask(summary.id, deviceID: fixture.owner)
        }
        #expect(try await service.store.claimQueuedReply() == nil)
        #expect(await service.store.snapshot().context.calls.count == 1)
    }
}
