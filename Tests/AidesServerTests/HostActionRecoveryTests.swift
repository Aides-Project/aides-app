#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Stop between committed transactions, then reopen the real workspace.
/// Only the provider frame and the PTY endpoint are synthetic.
struct HostActionRecoveryTests {
    enum Cut: CaseIterable, Sendable {
        case pending, approved, dispatched, lostResponse, returned, failed, exitObserved

        var beforeDispatch: Bool { self == .pending || self == .approved }
        var uncertain: Bool { self == .dispatched || self == .lostResponse }
        var recovery: RunSummary.HostRecovery {
            if beforeDispatch { return .approvalExpired }
            return uncertain ? .resultUnknown : .receiptSaved
        }
        var code: Int32? { self == .returned ? 7 : self == .exitObserved ? 11 : nil }
    }

    private actor Receiver: WebAccess, TerminalAccess {
        let cut: Cut
        let id = UUID()
        private(set) var launches = 0

        init(_ cut: Cut) { self.cut = cut }
        func start(command: String) throws -> TerminalFrame {
            try #require(command == "FIXTURE-ONLY-Q73")
            launches += 1
            if cut == .lostResponse { throw TerminalAccessError.failed }
            if cut == .failed { throw TerminalAccessError.invalid }
            let live = cut == .exitObserved
            return .init(id: id, text: "PRIVATE-OUTPUT-Z51", running: live,
                         exitCode: live ? nil : 7, truncated: false)
        }
        func read(id: UUID) throws -> TerminalFrame {
            try #require(id == self.id && cut == .exitObserved)
            return .init(id: id, text: "PRIVATE-TAIL-J83", running: false, exitCode: 11, truncated: false)
        }
        func read(id: UUID, waitSeconds: Int) throws -> TerminalFrame { try read(id: id) }
        func stop(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func write(id: UUID, input: String) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func close() {}
        func search(query: String) throws -> [WebHit] { throw WebAccessError.denied }
        func open(url: String, offset: Int) throws -> WebPage { throw WebAccessError.denied }
    }

    private struct Step: Sendable {
        let prompt: AgentActionPrompt
        let call: UUID
        let action: AgentHostAction
        let session: AgentToolSession
    }

    private func begin(_ claim: ClaimedReply, on service: AidesService, model: ModelProfile,
                       receiver: Receiver) async throws -> Step {
        let state = await service.store.snapshot()
        let offer = try #require(state.context.requests[claim.run.id]?.ordinaryHostOffer)
        let access = try #require(AgentToolAccess(ordinary: offer))
        let session = AgentToolSession(access: access, web: receiver, terminal: receiver)
        let output = #"{"action":"terminal_start","command":"FIXTURE-ONLY-Q73"}"#
        let action = try AgentHostAction(output, access: access)
        let proposed = try #require(session.review(action, claim: claim, model: model))
        let call = UUID()
        let prompt = try await service.store.update { live in
            try live.reserveCall(call, for: claim, purpose: .reply, modelID: model.id)
            live.context.calls[call]?.dispatchedAt = .now
            let answer = CallResult(id: call, output: .init(text: output, inputTokens: 15, outputTokens: 6))
            let received = live.receive(answer, for: claim.owner)
            try #require(received)
            let prompt = try live.beginHostReview(proposed, owner: claim.owner, call: call, action: action)
            live.revise()
            return prompt
        }
        return Step(prompt: prompt, call: call, action: action, session: session)
    }

    private func reviewer(_ service: AidesService, for claim: ClaimedReply) async throws -> PairedReviewClient {
        let pairing = try await service.pair(code: service.host.createInvite(), name: "Reviewer")
        return PairedReviewClient(service, workspace: claim.owner.workspaceID, pairing: pairing)
    }

    /// The endpoint can receive a command before SQLite records the return
    /// frame. Losing that frame must never make the command runnable again.
    private func interrupt(_ cut: Cut, step: Step, claim: ClaimedReply, reviewer: PairedReviewClient,
                           model: ModelProfile) async throws -> AgentToolReceipt? {
        let store = reviewer.service.store
        if cut == .pending { return nil }
        try await store.update {
            try $0.recordHostDecision(step.prompt, owner: claim.owner, reviewer: reviewer.session, allow: true)
        }
        if cut == .approved { return nil }
        try await store.update { try $0.decideHostReview(step.prompt, owner: claim.owner, allow: true) }
        var session = step.session
        let check: @Sendable () async throws -> Void = {
            try claim.validate(in: await store.snapshot(), model: model)
        }
        let receipt = try await session.execute(step.action, local: true, authorize: check)
        if cut == .dispatched { return receipt }
        try await store.update { try $0.finishHostReview(step.prompt, owner: claim.owner, receipt: receipt) }
        if cut == .exitObserved {
            try #require(receipt.running == true && receipt.exitCode == nil)
            let read = try AgentHostAction(#"{"action":"terminal_read","session":"T1"}"#, access: session.access)
            let tail = try await session.execute(read, local: true, authorize: check)
            try #require(tail.exitCode == 11)
            try await store.update { live in
                try live.observeHostRead(owner: claim.owner, receipt: tail)
                var late = tail
                late.exitCode = 0
                try live.observeHostRead(owner: claim.owner, receipt: late)
            }
        }
        return receipt
    }

    private func verifyProjection(_ server: AidesService, after cursor: SyncCursor, task: UUID,
                                  device: UUID, cut: Cut, record: HostActionRecord) async throws {
        let page = try await server.changes(after: cursor, deviceID: device, timeout: .zero)
        let bytes = try AppJSON.encoder().encode(page)
        let fullBytes = try AppJSON.encoder().encode(try await server.bootstrap(deviceID: device))
        let delta = try AppJSON.decoder().decode(SyncPage.self, from: bytes)
        let full = try AppJSON.decoder().decode(SyncBootstrap.self, from: fullBytes)
        let patch = try #require(delta.commits.flatMap(\.patches).compactMap(\.task).last { $0.id == task })
        let snapshot = try #require(full.state.tasks.first { $0.id == task })
        for summary in [patch, snapshot] {
            #expect(summary.hostRecovery == cut.recovery)
            #expect(summary.hostExitCode == cut.code)
            #expect(summary.agentActionReview != true)
        }
        let wire = String(decoding: bytes + fullBytes, as: UTF8.self)
        let privateValues: [String?] = [record.arguments, record.promptDigest, record.credentialSeal, record.resultDigest,
                                        record.readDigest, "FIXTURE-ONLY-Q73", "PRIVATE-OUTPUT-Z51", "PRIVATE-TAIL-J83"]
        for privateValue in privateValues.compactMap({ $0 }) {
            #expect(!wire.contains(privateValue))
        }
    }

    @Test(arguments: Cut.allCases)
    func restartTwicePreservesTheDispatchBoundary(_ cut: Cut) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let claim = try await ContinuityConversation(fixture: f).submit("Inspect the sample.", peer: true)
        let task = claim.run.id
        let r = try await reviewer(f.service, for: claim)
        let receiver = Receiver(cut)
        let step = try await begin(claim, on: f.service, model: f.model, receiver: receiver)
        let receipt = try await interrupt(cut, step: step, claim: claim, reviewer: r, model: f.model)
        let cursor = try await f.service.bootstrap(deviceID: f.peer).cursor
        let disk = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let persisted = try #require(disk.runs.first { $0.id == task }?.hostReview)
        #expect(persisted.id == step.prompt.id && persisted.call == step.call)
        #expect(persisted.requester == f.peer && persisted.executor == f.owner)
        #expect(persisted.reviewer == (cut == .pending ? nil : r.id))
        let arguments = try step.action.fingerprint()
        #expect(persisted.arguments == arguments)
        #expect(persisted.decision == (cut == .pending ? nil : true))
        if cut == .dispatched { #expect(persisted.status == .dispatching && persisted.resultDigest == nil) }
        let privateRow = String(decoding: try AppJSON.encoder().encode(persisted), as: UTF8.self)
        for value in [step.prompt.value, "PRIVATE-OUTPUT-Z51", "PRIVATE-TAIL-J83", r.session.credential] {
            #expect(!privateRow.contains(value))
        }

        let first = try await AidesService(host: f.service.host)
        let event = try #require(try await first.taskProgress(task, after: 0, deviceID: f.peer).summary)
        let second = try await AidesService(host: f.service.host)
        let next = try #require(try await second.taskProgress(task, after: 0, deviceID: f.owner).summary)
        #expect(event.sequence == next.sequence && next.attemptID == claim.owner.attemptID)
        let latest = await second.store.snapshot()
        let run = try #require(latest.runs.first { $0.id == task })
        let record = try #require(run.hostReview)
        #expect(run.status == next.status)
        #expect(record.id == persisted.id && record.attempt == claim.owner.attemptID)
        #expect(latest.app.metrics.requests == 1 && latest.context.calls[step.call]?.receivedAt != nil)
        #expect(latest.app.chats.first?.messages.contains { $0.id == task } == false)
        #expect(try await second.store.claimQueuedReply() == nil)
        if cut.beforeDispatch {
            #expect(run.status == .waiting && record.status == .expired)
            #expect(latest.context.requests[task]?.hostActionAttempt == nil)
        } else if cut.uncertain {
            #expect(run.status == .waiting && record.status == .unknown)
            #expect(next.reason == .deliveryUnknown)
        } else {
            #expect(run.status == .waiting)
            #expect(record.status == (cut == .failed ? .failed : .returned))
            #expect(record.exitCode == cut.code)
            #expect((record.readDigest != nil) == (cut == .exitObserved))
        }
        let returnedDigest = try receipt?.fingerprint()
        #expect(record.resultDigest == (cut == .dispatched ? nil : returnedDigest))
        for device in [f.owner, f.peer] {
            try await verifyProjection(second, after: cursor, task: task, device: device, cut: cut, record: record)
        }
        if let receipt {
            await #expect(throws: ObsoleteAttempt.self) {
                try await second.store.update { try $0.finishHostReview(step.prompt, owner: claim.owner, receipt: receipt) }
            }
        }
        if cut.beforeDispatch {
            _ = try await second.resumeTask(task, after: next.sequence, deviceID: f.peer)
            let fresh = try #require(try await second.store.claimQueuedReply())
            try #require(fresh.owner != claim.owner && fresh.run.id == task)
            let proposal = try await begin(fresh, on: second, model: f.model, receiver: receiver)
            #expect(proposal.prompt.id != step.prompt.id && proposal.call != step.call)
            await #expect(throws: ObsoleteAttempt.self) {
                try await second.store.update { try $0.decideHostReview(proposal.prompt, owner: fresh.owner, allow: true) }
            }
        } else if cut.uncertain {
            await #expect(throws: (any Error).self) {
                try await second.resumeTask(task, after: next.sequence, deviceID: f.peer)
            }
            await #expect(throws: (any Error).self) { try await second.resumeTask(task) }
        } else {
            #expect(latest.canContinueReviewedHostActions(task))
            var damaged = latest
            damaged.context.calls[step.call] = nil
            #expect(damaged.retryRequiresNewMessage(task))
            damaged = latest
            let offset = try #require(damaged.runs.firstIndex { $0.id == task })
            damaged.runs[offset].hostReview?.running = true
            damaged.runs[offset].hostReview?.status = .returned
            #expect(damaged.retryRequiresNewMessage(task))
            damaged = latest
            damaged.runs[offset].hostReview?.resultDigest = nil
            #expect(damaged.retryRequiresNewMessage(task))
            damaged = latest
            damaged.runs[offset].hostReview?.credentialSeal = "stale"
            #expect(damaged.retryRequiresNewMessage(task))
            _ = try await second.resumeTask(task, after: next.sequence, deviceID: f.peer)
            let renewed = try #require(try await second.store.claimQueuedReply())
            #expect(renewed.run.id == task && renewed.owner != claim.owner)
            #expect(renewed.run.hostReview?.resultDigest == returnedDigest)
            #expect(try renewed.repeatsPriorLaunch(step.action) == (cut != .failed))
            let reopened = await second.store.snapshot()
            #expect(reopened.context.requests[task]?.hostActionAttempt == nil)
            #expect(reopened.context.calls[step.call]?.attemptID == claim.owner.attemptID)
            #expect(reopened.app.metrics.requests == 1)
            #expect(await receiver.launches == 1)
            await #expect(throws: ObsoleteAttempt.self) {
                try await second.store.update { try $0.decideHostReview(step.prompt, owner: renewed.owner, allow: true) }
            }
        }
        await #expect(throws: ObsoleteAttempt.self) {
            try await second.store.update { try $0.decideHostReview(step.prompt, owner: claim.owner, allow: true) }
        }
        #expect(await receiver.launches == (cut.beforeDispatch ? 0 : 1))
    }

    @Test func aLaterUnansweredPromptCannotMakeAnEarlierEffectReplayable() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let claim = try await ContinuityConversation(fixture: f).submit("Inspect two samples.", peer: true)
        let task = claim.run.id
        let r = try await reviewer(f.service, for: claim)
        let receiver = Receiver(.returned)
        let first = try await begin(claim, on: f.service, model: f.model, receiver: receiver)
        let receipt = try #require(try await interrupt(.returned, step: first, claim: claim, reviewer: r, model: f.model))
        let second = try await begin(claim, on: f.service, model: f.model, receiver: receiver)
        let cursor = try await f.service.bootstrap(deviceID: f.peer).cursor
        let server = try await AidesService(host: f.service.host)
        let run = try #require(await server.store.snapshot().runs.first { $0.id == task })
        let prior = try #require(run.hostActionHistory?.first)
        let digest = try receipt.fingerprint()
        #expect(prior.id == first.prompt.id && prior.status == .returned && prior.resultDigest == digest)
        #expect(run.hostReview?.id == second.prompt.id && run.hostReview?.status == .expired)
        #expect(run.status == .failed)
        try await verifyProjection(server, after: cursor, task: task, device: f.peer, cut: .returned, record: prior)
        await #expect(throws: (any Error).self) { try await server.resumeTask(task) }
        #expect(await receiver.launches == 1)
    }

    @Test func completedReplyRetainsOneReceiptWithoutRecoveryOrReapproval() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let claim = try await ContinuityConversation(fixture: f).submit("Inspect the sample.", peer: true)
        let r = try await reviewer(f.service, for: claim)
        let receiver = Receiver(.returned)
        let step = try await begin(claim, on: f.service, model: f.model, receiver: receiver)
        let receipt = try #require(try await interrupt(.returned, step: step, claim: claim, reviewer: r, model: f.model))
        let final = CallResult(id: UUID(), output: .init(text: "Synthetic final reply.", inputTokens: 19, outputTokens: 7))
        try await f.service.store.update { state in
            try state.reserveCall(final.id, for: claim, purpose: .reply, modelID: f.model.id)
            state.context.calls[final.id]?.dispatchedAt = .now
            var trace = ContextTrace()
            trace.restricted = true
            trace.approved = true
            try state.completeReply(claim, model: f.model, result: final, trace: trace)
        }
        let server = try await AidesService(host: f.service.host)
        let latest = await server.store.snapshot()
        let task = claim.run.id
        let run = try #require(latest.runs.first { $0.id == task })
        #expect(run.status == .completed && run.hostReview?.status == .returned)
        let digest = try receipt.fingerprint()
        #expect(run.hostReview?.resultDigest == digest)
        #expect(run.hostReview?.exitCode == 7 && run.hostActionHistory?.isEmpty != false)
        #expect(latest.app.metrics.requests == 2)
        for device in [f.peer, f.owner] {
            let snapshot = try await server.bootstrap(deviceID: device).state
            let summary = try #require(snapshot.tasks.first { $0.id == task })
            #expect(summary.hostRecovery == nil && summary.agentActionReview != true)
            let replies = snapshot.chats.flatMap(\.messages).filter { $0.id == task }
            #expect(replies.map(\.text) == [final.output.text])
        }
        #expect(try await server.store.claimQueuedReply() == nil)
        await #expect(throws: (any Error).self) { try await server.resumeTask(task) }
        #expect(await receiver.launches == 1)
    }

    enum Change: CaseIterable, Sendable { case rotateHost, revokeReviewer, replaceCredential }

    @Test(arguments: Change.allCases)
    func decisionDoesNotSurviveAuthorityChange(_ change: Change) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let claim = try await ContinuityConversation(fixture: f).submit("Check a sample.", peer: true)
        let r = try await reviewer(f.service, for: claim)
        let receiver = Receiver(.approved)
        let step = try await begin(claim, on: f.service, model: f.model, receiver: receiver)
        let ask = Task {
            try await AgentActionReviews.shared.ask(step.prompt, owner: claim.owner) {
                _ = try await f.service.store.snapshot().checkedHostReview(step.prompt, owner: claim.owner)
            }
        }
        defer { ask.cancel() }
        let (pending, ticket) = try await r.pending(claim.run.id)
        try #require(pending == step.prompt)
        try await r.decide(pending, proof: ticket, allow: true)
        try #require(try await ask.value)
        switch change {
        case .rotateHost:
            for id in [f.peer, f.owner] {
                var registration = DeviceCall(.register, workspace: claim.owner.workspaceID)
                registration.profile = .init(id, alias: "Fixture")
                registration.localProof = try f.service.host.createDesktopProof(workspace: claim.owner.workspaceID, device: id)
                let board = try await f.service.deviceCall(registration, device: id).board
                try #require(board.host == id)
            }
            let offer = try #require(await f.service.store.snapshot().agentToolOffer(for: f.peer))
            #expect(offer.host == step.prompt.offer.host && offer.executionRevision != step.prompt.offer.executionRevision)
        case .revokeReviewer:
            _ = try await f.service.revoke(r.id, deviceID: f.owner)
            #expect(await f.service.store.snapshot().runs.first?.status == .cancelled)
        case .replaceCredential:
            try await f.service.store.update { state in
                state.tokenOwners[r.session.credential] = nil
                state.tokenOwners[AidesServer.Host.digest(AidesServer.Host.token())] = r.id
                state.revise()
            }
            let live = await f.service.store.snapshot()
            try live.requirePairedDevice(r.id)
            #expect(throws: (any Error).self) { try r.session.validate(in: live) }
        }
        await #expect(throws: (any Error).self) {
            try await f.service.store.update { try $0.decideHostReview(step.prompt, owner: claim.owner, allow: true) }
            var session = step.session
            _ = try await session.execute(step.action, local: true) {
                try claim.validate(in: await f.service.store.snapshot(), model: f.model)
            }
        }
        #expect(await f.service.store.snapshot().context.requests[claim.run.id]?.hostActionAttempt == nil)
        #expect(await receiver.launches == 0)
    }

    @Test func oldOrdinaryRequestCannotAcquireAnOfferAfterRestart() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let claim = try await ContinuityConversation(fixture: f).submit("Old request.", peer: true)
        let task = claim.run.id
        try await f.service.store.update { live in
            live.context.requests[task]?.basis?.selectionPolicy = 3
            live.context.requests[task]?.basis?.ordinaryToolsVersion = 1
            live.context.requests[task]?.basis?.hostToolOffer = nil
        }
        let server = try await AidesService(host: f.service.host)
        let state = await server.store.snapshot()
        let request = try #require(state.context.requests[task])
        #expect(state.agentToolOffer(for: f.peer) != nil)
        #expect(request.ordinaryHostOffer == nil && request.actionReviewOffer == nil)
        #expect(state.chatState(for: f.peer).tasks.first?.agentActionReview != true)
        let event = try #require(try await server.taskProgress(task, after: 0, deviceID: f.peer).summary)
        await #expect(throws: (any Error).self) {
            try await server.resumeTask(task, after: event.sequence, deviceID: f.peer)
        }
        #expect(try await server.store.claimQueuedReply() == nil)
    }
}
#endif
