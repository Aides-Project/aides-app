import AidesCore
import Foundation
import Testing
import struct Vapor.Abort
@testable import AidesServer

extension OperationFixture {
    /// Exercise ledger events against a real, current grant. Local inference
    /// alone no longer permits sharing the question with a worker.
    func submitSharedSubagentQuestion(_ text: String, using profile: ModelProfile? = nil) async throws -> ClaimedReply {
        let state = await service.store.snapshot()
        let route = try #require(ChatModelRoute(profile ?? model, in: state.app))
        try #require(route.kind.isLocal && ComparisonLayout.permitsWholeReview(text))
        var selection = TurnSelection(revision: try #require(state.contextRevision))
        selection.modelID = route.modelID
        selection.preferenceRevision = state.app.settings.preferenceRevision
        selection.lookup = true
        selection.subagents = true
        selection.sharedSubagentInput = SharedSubagentInput(text)
        let message = NewMessage(text: text, modelID: route.modelID, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        _ = try await service.message(in: chat.id, input: message, deviceID: owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let pin = try #require(await service.store.snapshot().context.requests[claim.run.id])
        try #require(pin.basisVersion == 11 && pin.permitsSubagents)
        return claim
    }
}

struct SubagentLedgerTests {
    private let first = SubagentProgress(id: UUID(), ordinal: 1, local: true, source: .message)
    private let second = SubagentProgress(id: UUID(), ordinal: 2, local: true, source: .message)

    @Test func parallelTransitionsPreserveSiblingStateAndParentCheckpoint() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let claim = try await f.submitSharedSubagentQuestion("Compare the advantages and disadvantages of two approaches. Plasma Orchard.")
        let store = f.service.store
        let start = try await f.service.bootstrap(deviceID: f.peer)
        let checkpoint = TaskCheckpoint(claim: claim, step: 1)
        _ = try await store.recordProgress(claim, stepID: UUID(), expectedStep: 0, phase: .searching,
                                           checkpoint: checkpoint)
        try await store.updateSubagent(claim, event: .spawn([first, second]))
        async let a = store.updateSubagent(claim, event: .start(first.id))
        async let b = store.updateSubagent(claim, event: .start(second.id))
        _ = try await (a, b)
        let running = try await store.subagents(claim)
        #expect(running.map(\.stage) == [.running, .running])
        let partial = try await store.updateSubagent(claim, event: .finish(second.id, .completed))
        #expect(partial.map(\.stage) == [.running, .completed])
        let parent = try await store.recordProgress(claim, stepID: UUID(), expectedStep: 1, phase: .verified,
            verified: 1, missing: 1, checkpoint: TaskCheckpoint(claim: claim, step: 2))
        #expect(parent.subagents == partial)
        try await store.updateSubagent(claim, event: .finish(first.id, .timedOut))
        let summary = try await store.inspect { state, tx in
            let ledger = TaskLedger(tx)
            let point = try ledger.resumeCheckpoint(claim, in: state)
            return try (point?.step, ledger.summary(claim.run.id)?.step)
        }
        #expect(summary.0 == 2 && summary.1 == 2)
        let changes = try await f.service.changes(after: start.cursor, deviceID: f.peer, timeout: .zero)
        let events = changes.commits.flatMap(\.events)
        #expect(events.count == 7)
        #expect(events.last?.subagents?.map(\.stage) == [.timedOut, .completed])
        #expect(events.last?.verified == 1 && events.last?.missing == 1)
        #expect(changes.revision == start.state.revision)
        #expect(!String(decoding: try AppJSON.encoder().encode(events), as: UTF8.self).contains("Plasma Orchard"))
        let plan = try await chat.plan(claim)
        try await chat.complete(claim, plan)
        let finished = try await f.service.taskProgress(claim.run.id, after: 0, deviceID: f.peer)
        #expect(finished.summary?.status == .completed && finished.summary?.subagents == events.last?.subagents)
        let bootstrap = try await f.service.bootstrap(deviceID: f.peer)
        #expect(bootstrap.archivedProgress?[claim.run.id] == claim.origin)
    }

    @Test func cancellationBindsTheAttemptChildAndRoundAndWakesObserver() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let claim = try await f.submitSharedSubagentQuestion("Compare two approaches to the same problem.")
        let store = f.service.store
        let id = claim.run.id
        try await store.updateSubagent(claim, event: .spawn([first, second]))
        try await store.updateSubagent(claim, event: .start(first.id))
        try await store.updateSubagent(claim, event: .finish(first.id, .completed))
        try await store.updateSubagent(claim, event: .followUp(first.id))
        try await store.updateSubagent(claim, event: .start(first.id, round: 2))
        let input = SubagentCancellation(attemptID: claim.owner.attemptID, round: 2)
        for invalid in [SubagentCancellation(attemptID: UUID(), round: 2),
                        SubagentCancellation(attemptID: claim.owner.attemptID, round: 1)] {
            await #expect(throws: (any Error).self) {
                try await f.service.cancelSubagent(id, child: first.id, input: invalid, deviceID: f.peer)
            }
        }
        await #expect(throws: (any Error).self) {
            try await f.service.cancelSubagent(id, child: first.id, input: input, deviceID: UUID())
        }
        await #expect(throws: ObsoleteAttempt.self) {
            try await store.updateSubagent(claim, event: .finish(first.id, .completed))
        }
        try await store.inspect { state, tx in
            try TaskLedger(tx).requireRunningSubagent(claim, id: first.id, round: 2, in: state)
        }
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await store.waitForSubagentStop(claim, id: first.id, round: 2)
                return true
            }
            group.addTask {
                try await Task.sleep(for: .seconds(3))
                return false
            }
            defer { group.cancelAll() }
            _ = try await f.service.cancelSubagent(id, child: first.id, input: input, deviceID: f.peer)
            let stopped = try await group.next()
            #expect(stopped == true)
        }
        let after = try await f.service.taskProgress(id, after: 0, deviceID: f.owner)
        #expect(after.summary?.subagents?.map(\.stage) == [.cancelled, .queued])
        _ = try await f.service.cancelSubagent(id, child: first.id, input: input, deviceID: f.owner)
        await #expect(throws: ObsoleteAttempt.self) {
            try await store.inspect { state, tx in
                try TaskLedger(tx).requireRunningSubagent(claim, id: first.id, round: 2, in: state)
            }
        }
        await #expect(throws: ObsoleteAttempt.self) {
            try await store.updateSubagent(claim, event: .finish(first.id, .completed, round: 2))
        }
        let check = try await f.service.taskProgress(id, after: 0, deviceID: f.peer)
        #expect(after.summary == check.summary && check.summary?.status == .running)
        _ = try await f.service.cancelTask(id, deviceID: f.owner)
        let stopped = try await f.service.taskProgress(id, after: 0, deviceID: f.peer)
        #expect(stopped.summary?.status == .cancelled)
        #expect(stopped.summary?.subagents?.map(\.stage) == [.cancelled, .cancelled])
    }

    @Test func interruptionRetainsHistoryAndBlocksReplayOnTheNextClaim() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let claim = try await f.submitSharedSubagentQuestion("Compare attention and memory.")
        let id = claim.run.id
        let store = f.service.store
        try await store.updateSubagent(claim, event: .spawn([first]))
        try await store.updateSubagent(claim, event: .start(first.id))
        try await store.updateSubagent(claim, event: .spawn([second]))
        #expect(try await store.hasPriorSubagents(claim) == false)
        let live = try await store.subagents(claim)
        try #require(live.map(\.stage) == [.running, .queued])
        // No model receipt can trigger this recovery. Opening a team in
        // the progress journal alone spends this v11 grant on restart.
        try #require(await store.snapshot().context.calls.isEmpty)
        let restarted = try await AidesService(host: f.service.host)
        let page = try await restarted.taskProgress(id, after: 0, deviceID: f.peer)
        let stopped = try #require(page.summary)
        try #require(stopped.status == .failed && stopped.attemptID == claim.owner.attemptID)
        let children = try #require(stopped.subagents)
        #expect(children.map(\.id) == [first.id, second.id])
        #expect(children.map(\.stage) == [.cancelled, .cancelled])
        #expect(children.allSatisfy { $0.local && $0.sentToCloud == nil })
        #expect(page.events.contains { $0.subagents == live })
        #expect(try await restarted.store.claimQueuedReply() == nil)
        for sequence in [stopped.sequence, nil] {
            do {
                _ = try await restarted.resumeTask(id, after: sequence, deviceID: f.owner)
                Issue.record("A journaled team was reopened for a second attempt.")
            } catch let refusal as Abort {
                #expect(refusal.status == .conflict)
            }
        }
        #expect(try await restarted.store.claimQueuedReply() == nil)
        await #expect(throws: ObsoleteAttempt.self) {
            try await restarted.store.updateSubagent(claim, event: .spawn([first]))
        }
        await #expect(throws: ObsoleteAttempt.self) {
            try await restarted.store.updateSubagent(claim, event: .finish(first.id, .completed))
        }
        let recorded = try await restarted.store.inspect { _, tx in
            try TaskLedger(tx).summary(id)?.subagentAttempt
        }
        #expect(recorded == claim.owner.attemptID)
        let history = try await restarted.taskProgress(id, after: 0, deviceID: f.peer)
        #expect(history.events == page.events && history.summary == stopped)
        let restored = await restarted.store.snapshot()
        #expect(restored.runs.map(\.id) == [id] && restored.context.calls.isEmpty)
        #expect(restored.runs.first?.summary().error == RunSummary.reselectForNewMessage)
        #expect(restored.context.requests[id]?.attemptID == claim.owner.attemptID)
    }

    @Test func childProgressCannotResealAlteredCheckpointBytes() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let claim = try await f.submitSharedSubagentQuestion("Compare two designs.")
        let store = f.service.store
        _ = try await store.recordProgress(claim, stepID: UUID(), expectedStep: 0, phase: .searching,
                                           checkpoint: .init(claim: claim, step: 1))
        try await store.auxiliary { _, tx in
            var point = TaskCheckpoint(claim: claim, step: 1)
            point.accounted = 2
            try tx.write("UPDATE sync_v1_checkpoint SET payload=? WHERE task=?",
                         [.blob(try AppJSON.encoder().encode(point)), .id(claim.run.id)])
        }
        try await store.updateSubagent(claim, event: .spawn([first]))
        await #expect(throws: CheckpointError.self) {
            try await store.inspect { _, tx in try TaskLedger(tx).checkpoint(claim) }
        }
        let stale = SubagentProgress(id: first.id, ordinal: 2, local: true, source: .message)
        let wrongRoute = SubagentProgress(id: UUID(), ordinal: 2, local: false, source: .message)
        for candidate in [stale, wrongRoute] {
            await #expect(throws: ObsoleteAttempt.self) {
                try await store.updateSubagent(claim, event: .spawn([candidate]))
            }
        }
        #expect(try await store.subagents(claim) == [first])
    }
}
