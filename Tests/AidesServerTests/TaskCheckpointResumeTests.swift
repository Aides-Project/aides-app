import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct TaskCheckpointResumeTests {
    enum Change: CaseIterable, Sendable {
        case appendCorrection, replaceReceipt, forgetVerifiedStep, loseRestriction
    }

    // Commit through the app. Simulate a crash after claiming an approved
    // retry but before dispatching the process. Only the corruptions below
    // use a test-only storage write. No process or model is run after them.
    @Test(arguments: Change.allCases)
    func restartChecksTheOriginalGoalAndReceipts(_ change: Change) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let binding = try #require(await store.snapshot().chatState.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true, report: "test.md")
        let input = NewMessage(text: "Run check.sh and create test.md", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, operation: intent)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let first = try #require(try await store.claimQueuedReply())
        let id = first.run.id
        try await f.sendFollowUp(to: first, mode: .steer, "Leave the private label NIGHT-FERRY out of the reply.")
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let runtime = AgentRuntime(first, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: .init(workspace: f.service.host.directory), useLoop: true)
        try #require(await runtime.run() == .waiting)
        let review = try await f.service.operationDetails(id, device: f.peer)
        let pending = try #require(review.entries.last)
        try #require(pending.action == .validate && pending.status == .pending)
        let decision = OperationDecision(id: pending.id, fingerprint: pending.fingerprint,
                                         sequence: try #require(review.sequence), approve: true)
        _ = try await f.service.decide(id, input: decision, device: f.peer)
        let owner = try #require(try await store.claimQueuedReply())
        try #require(owner.run.id == id && owner.owner != first.owner)
        let server = try await AidesService(host: f.service.host)
        let page = try await server.taskProgress(id, after: 0, deviceID: f.peer)
        let wait = try #require(page.summary)
        try #require(wait.status == .waiting && wait.attemptID == owner.owner.attemptID)

        switch change {
        case .appendCorrection:
            let state = await server.store.snapshot()
            let route = try #require(ChatModelRoute(f.model, in: state.chatState))
            let request = ChatFollowUpRequest(workspaceID: wait.workspaceID, chatID: f.chat.id, taskID: id,
                originMessageID: first.origin, attemptID: wait.attemptID, requestID: UUID(), mode: .steer,
                text: "更正，最终回复只列出核对结果。", expectedRoute: route, approveCloud: false)
            _ = try await server.followUp(in: f.chat.id, input: request, deviceID: f.owner)
            _ = try await server.resumeTask(id, after: wait.sequence, deviceID: f.peer)
            let resumed = try #require(try await server.store.claimQueuedReply())
            #expect(resumed.run.id == id && resumed.owner != owner.owner)
            let latest = await server.store.snapshot()
            #expect(latest.context.requests[id]?.steering.sequence == 2)
            return
        case .replaceReceipt, .forgetVerifiedStep:
            try await server.store.auxiliary { state, tx in
                let ledger = TaskLedger(tx)
                var book = try ledger.operations(owner.run, in: state)
                if change == .replaceReceipt {
                    book.entries[0].payloadDigest = String(repeating: "a", count: 64)
                } else {
                    // A stale, but individually valid, earlier version of this row.
                    book.entries.removeAll()
                }
                try ledger.saveOperations(book)
            }
        case .loseRestriction:
            try await server.store.update { state in
                state.context.requests[id]?.followUps = nil
                state.revise()
            }
        }
        await #expect(throws: (any Error).self) {
            try await server.resumeTask(id, after: wait.sequence, deviceID: f.peer)
        }
        #expect(await server.store.snapshot().runs.first?.status == .waiting)
        #expect(try await server.store.claimQueuedReply() == nil)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "test.md").path))
    }
}
