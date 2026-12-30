import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct TaskCheckpointResumeTests {
    enum Change: CaseIterable, Sendable {
        case unchanged, appendCorrection, replaceReceipt, forgetVerifiedStep, loseRestriction, expireConsent, changeHost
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
        let approved = try await store.operationBook(owner)
        try #require(approved.completed == 1 && approved.entries.first?.operation.action == .inspect)
        try #require(approved.current?.status == .approved && approved.current?.operation.action == .validate)
        // Any steer makes this plan read-only. Establish the real approval
        // first, then checkpoint a correction before the interrupted launch.
        let restricted = change == .appendCorrection || change == .loseRestriction
        if restricted {
            try await f.sendFollowUp(to: owner, mode: .steer, "Leave the private label NIGHT-FERRY out of the reply.")
            let previous = try await store.inspect { state, tx in
                try TaskLedger(tx).resumeCheckpoint(owner, in: state)
            }
            let saved = try #require(previous)
            var point = TaskCheckpoint(claim: owner, step: 1)
            point.evidence = saved.evidence
            point.decision = saved.decision
            point.accounted = saved.accounted
            point.device = saved.device
            _ = try await store.recordProgress(owner, stepID: UUID(), expectedStep: 0, phase: .adjusted,
                verified: approved.completed, missing: 3, checkpoint: point)
        }
        let server = try await AidesService(host: f.service.host)
        let page = try await server.taskProgress(id, after: 0, deviceID: f.peer)
        let wait = try #require(page.summary)
        try #require(wait.status == .waiting && wait.attemptID == owner.owner.attemptID)

        let continuation = try await server.store.inspect { state, tx in
            try TaskLedger(tx).resumeCheckpoint(owner, in: state)?.continuation
        }
        let cursor = try #require(continuation)
        #expect(cursor.goalSequence == (restricted ? 1 : 0))
        #expect(cursor.verified == [approved.entries[0].operation.id])
        #expect(cursor.remaining.first == pending.id)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "test.md").path))

        switch change {
        case .unchanged:
            _ = try await server.resumeTask(id, after: wait.sequence, deviceID: f.peer)
            let resumed = try #require(try await server.store.claimQueuedReply())
            let book = try await server.store.operationBook(resumed)
            #expect(book.completed == 1 && book.current?.status == .approved)
            #expect(book.current?.fingerprint == pending.fingerprint && book.current?.goalSequence == nil)
            #expect(book.entries.first?.outputDigest == approved.entries.first?.outputDigest)
            return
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
            let book = try await server.store.operationBook(resumed)
            #expect(book.completed == 1 && book.current?.status == .denied)
            #expect(book.current?.reason == "steeredBeforeLaunch" && book.current?.goalSequence == nil)
            #expect(book.entries.first?.outputDigest == approved.entries.first?.outputDigest)
            #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "test.md").path))
            return
        case .replaceReceipt, .forgetVerifiedStep:
            try await server.store.auxiliary { state, tx in
                let ledger = TaskLedger(tx)
                var book = try ledger.operations(owner.run, in: state)
                if change == .replaceReceipt {
                    book.entries[0].outputDigest = String(repeating: "a", count: 64)
                } else {
                    // A stale, but individually valid, earlier version of this row.
                    book.entries.removeAll()
                }
                try ledger.saveOperations(book)
            }
        case .expireConsent:
            // A saved continuation cannot renew an expired approval.
            try await server.store.auxiliary { state, tx in
                let ledger = TaskLedger(tx)
                var book = try ledger.operations(owner.run, in: state)
                try #require(book.current?.status == .approved)
                let index = book.completed
                book.entries[index].expires = Date(timeIntervalSince1970: 1)
                try ledger.saveOperations(book)
            }
        case .changeHost:
            // Both peers remain paired. Only the execution host changed,
            // leaving the same project, binding and files in the workspace.
            let project = f.project.id, peer = f.peer
            try await server.store.update { state in
                let grant = try #require(state.checkFolders?[project])
                state.checkFolders?[project] = ProjectGrant(workspace: grant.workspace, area: grant.area,
                    project: project, grantor: peer, binding: grant.binding, path: grant.path,
                    root: grant.root, script: grant.script, digest: grant.digest, requester: grant.requester)
                state.revise()
            }
        case .loseRestriction:
            try await server.store.update { state in
                state.context.requests[id]?.followUps = nil
                state.revise()
            }
        }
        if change != .expireConsent {
            await #expect(throws: CheckpointError.self) {
                try await server.store.inspect { state, tx in
                    try TaskLedger(tx).resumeCheckpoint(owner, in: state)
                }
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

extension TaskCheckpointResumeTests {
    @Test func lateReceiptKeepsItsDispatchedGoalAcrossNewerUserInstructions() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let binding = try #require(await store.snapshot().chatState.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true, report: "private-file.md")
        let input = NewMessage(text: "Run check.sh and create private-file.md", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, operation: intent)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let update = try await f.sendFollowUp(to: claim, mode: .steer, "Call the summary Dockside.")
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let plan = try #require(pin.projectWork)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let book = try await store.operationBook(claim)
        let proposal = try gateway.proposal(plan.operations[0], pin: pin, book: book, state: state)
        _ = try await store.recordProgress(claim, stepID: UUID(), expectedStep: 0, phase: .searching,
            checkpoint: .init(claim: claim, step: 1), operation: proposal.record)
        let result = try await gateway.executeProject(proposal, claim: claim, model: f.model, store: store,
            manager: SandboxManager(), dispatched: proposal.record)
        try #require(result.status == .verified)
        _ = try await f.sendFollowUp(to: claim, mode: .queue, "Ask again after delivery.")
        let latest = try await f.sendFollowUp(to: claim, mode: .steer, "改用 Tidepool 标题。", by: f.owner)
        _ = try await store.recordProgress(claim, stepID: UUID(), expectedStep: 1, phase: .verified, verified: 1,
            missing: 3, checkpoint: .init(claim: claim, step: 2), operation: result)
        let delivered = try await store.operationBook(claim)
        #expect(delivered.entries.first?.goalSequence == update.sequence)
        let active = try #require(await store.snapshot().context.requests[claim.run.id])
        let facts = try delivered.observation(for: plan, updates: active.steering)
        #expect(facts.contains("after user update 1") && !facts.contains("after user update 2"))
        #expect(!facts.contains("private-file.md"))
        var old = delivered
        old.entries[0].goalSequence = nil
        #expect(try old.observation(for: plan, updates: active.steering).contains("Unversioned receipt"))
        let checkpoint = try await store.inspect { state, tx in
            try TaskLedger(tx).resumeCheckpoint(claim, in: state)
        }
        let cursor = try #require(checkpoint?.continuation)
        #expect(cursor.goalSequence == latest.sequence && cursor.executionDevice == f.owner)
        #expect(cursor.verified == [proposal.id])
        #expect(cursor.remaining == plan.operations.dropFirst().map(\.id))
        let encoded = String(decoding: try AppJSON.encoder().encode(checkpoint), as: UTF8.self)
        for privateValue in ["Dockside", "Tidepool", "private-file.md", "check.sh", f.folder.path, proposal.fingerprint] {
            #expect(!encoded.contains(privateValue))
        }
    }
}
