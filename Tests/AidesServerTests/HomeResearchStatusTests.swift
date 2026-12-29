import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct HomeResearchStatusTests {
    enum Stop: CaseIterable, Sendable {
        case beforeDispatch, disconnected, restarted, discarded, waitingBeforeDispatch, waitingAfterDispatch

        var dispatched: Bool { self != .beforeDispatch && self != .waitingBeforeDispatch }
        var unknown: Bool { dispatched && self != .discarded }
        var waiting: Bool { self == .waitingBeforeDispatch || self == .waitingAfterDispatch }
    }

    @Test(arguments: Stop.allCases)
    func checkTheSameTaskAcrossDevicesWithoutResuming(_ stop: Stop) async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = try await SubscriptionBudgetTests.subscriptionHost(fixture.service.host) { "" }
        let model = try await SubscriptionBudgetTests.authorize(service, device: fixture.owner)
        _ = try await service.enableCloudConnection(#require(model.connectionID), deviceID: fixture.owner)
        let before = try await service.bootstrap(deviceID: fixture.peer)
        let proposal = HomeResearchProposal(workspaceID: before.cursor.workspaceID, requestID: UUID(),
            chatID: fixture.chat.id, modelID: model.id, question: "Compare two delivery windows of 3 and 6 days.")
        let review = try await service.researchPreview(proposal, device: fixture.owner)
        let task = try await service.researchConfirm(review, device: fixture.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        try #require(claim.run.id == task.id && claim.isHomeResearch)
        if stop == .disconnected {
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.invalidConfiguration },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                localModels: service.localModels, client: client)
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: service.host.directory))
            #expect(await runtime.run() == .failed)
        } else {
            if stop.dispatched {
                let id = UUID()
                try await service.store.update { state in
                    try state.reserveCall(id, for: claim, purpose: .reply, modelID: model.id)
                    state.context.calls[id]?.dispatchedAt = .now
                }
                if stop == .discarded {
                    try await service.store.update { state in
                        // Usage alone cannot prove a report was saved.
                        let received = state.receiveUsage(id, for: claim.owner, inputTokens: 16,
                                                          outputTokens: 8, networkBytes: 100)
                        try #require(received)
                        state.revise()
                    }
                }
            }
            if stop != .restarted {
                try await service.store.update { state in
                    try state.stopReply(claim, status: stop.waiting ? .waiting : .failed, reason: "private-provider-error")
                }
            }
        }

        let restored = try await SubscriptionBudgetTests.subscriptionHost(service.host) { "" }
        let expected = stop.unknown ? RunSummary.researchOutcomeUnknown : RunSummary.researchNoReport
        let status: WorkStatus = stop.waiting ? .waiting : .failed
        let reason: ProgressReason = stop.unknown ? .deliveryUnknown : stop.waiting ? .interrupted : .unavailable
        let page = try await restored.changes(after: before.cursor, deviceID: fixture.peer, timeout: .zero)
        let delta = try #require(page.commits.flatMap(\.patches).compactMap(\.task).last { $0.id == task.id })
        #expect(delta.status == status && delta.researchFailure == expected)
        for device in [fixture.owner, fixture.peer] {
            let bootstrap = try await restored.bootstrap(deviceID: device)
            let summary = try #require(bootstrap.state.tasks.first { $0.id == task.id })
            #expect(summary.status == status && summary.error == expected)
            #expect(summary.inputMessageID == task.inputMessageID)
            let progress = try await restored.taskProgress(task.id, after: 0, deviceID: device)
            let final = try #require(progress.summary)
            #expect(final.reason == reason && final.status == status)
            #expect(final.originMessageID == task.inputMessageID && final.attemptID == claim.owner.attemptID)
            await #expect(throws: (any Error).self) {
                try await restored.resumeTask(task.id, after: final.sequence, deviceID: device)
            }
        }
        let receipt = try await restored.researchConfirm(review, device: fixture.owner)
        #expect(receipt.reference == task.reference && receipt.dispatched == stop.dispatched)
        #expect(receipt.outcomeUnknown == stop.unknown)
        #expect(try await restored.researchDetail(task.reference, device: fixture.owner).answer == nil)
        #expect(try await restored.store.claimQueuedReply() == nil)
        let state = await restored.store.snapshot()
        #expect(state.runs.map(\.id) == [task.id] && state.context.calls.count == (stop.dispatched ? 1 : 0))
    }

    @Test func ordinaryRepliesKeepTheirExistingGuidance() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let claim = try await ContinuityConversation(fixture: fixture).submit("Compare two estimates.")
        var state = await fixture.service.store.snapshot()
        try state.stopReply(claim, status: .failed, reason: Run.researchResponseFailed)
        let task = try #require(state.chatState.tasks.first { $0.id == claim.run.id })
        #expect(task.researchFailure == nil && task.error == "The reply failed. Check the model and try again.")
    }
}
