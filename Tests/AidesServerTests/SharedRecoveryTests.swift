#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import struct Vapor.Abort

/// Only the initial writer can emulate an old host. Reopen the actual SQLite
/// workspace through production recovery, with no provider or model running.
@Suite(.serialized)
struct SharedRecoveryTests {
    enum Grant: CaseIterable, Sendable {
        case oldLocal, oldCloud, local, cloud
        var legacy: Bool { self == .oldLocal || self == .oldCloud }
        var remote: Bool { self == .oldCloud || self == .cloud }
        var version: Int { legacy ? (remote ? 5 : 1) : 11 }
    }

    enum Stage: CaseIterable, Sendable {
        case queued, claimed, dispatched, progressOnly, revoked, completed
    }

    private static let question = "Compare the milestones for North and South."
    private static let answer = "No dates were provided."

    private static func open(_ host: AidesServer.Host) async throws -> AidesService {
        let blocked = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                  exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        return try await AidesService(host: host, jobClient: blocked, cloudCatalog: { _, _ in
            throw ModelExecutionError.unavailable
        })
    }

    private struct Fixture: Sendable {
        let service: AidesService
        let owner: UUID
        let sender: UUID
        let model: ModelProfile
        let chat: UUID
        let input: NewMessage

        init(_ root: URL, grant: Grant, review: Bool = false) async throws {
            let host = try AidesServer.Host(environment: [
                "AIDES_DATA_DIR": root.appending(path: "workspace").path,
                "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path
            ])
            let hostService = try await SharedRecoveryTests.open(host)
            service = hostService
            owner = try await hostService.pair(code: host.createInvite(), name: "Owner").deviceID
            sender = try await hostService.pair(code: host.createInvite(), name: "Sender").deviceID
            let connection = CloudConnection(method: .chatGPTSubscription, isEnabled: true, credentialRevision: 7)
            let profile = grant.remote
                ? ModelProfile(name: "Subscription", kind: .chatGPT, endpoint: "", model: "synthetic",
                               hasCredential: true, connectionID: connection.id)
                : ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
            model = profile
            let room = Chat(title: "Recovery", role: .task)
            chat = room.id
            try await hostService.store.update { state in
                state.app.chats = [room]
                state.app.models = [profile]
                state.app.cloudConnections = grant.remote ? [connection] : []
                if review {
                    let reviewer = ModelProfile(name: "Review", kind: .mlx, endpoint: "", model: "review-fixture",
                                                downloadAvailable: true)
                    state.app.models.append(reviewer)
                    state.app.settings.reviewModelID = reviewer.id
                }
                state.revise()
            }
            let state = await hostService.store.snapshot()
            let route = try #require(ChatModelRoute(profile, in: state.app))
            let text = SharedRecoveryTests.question
            var selection = TurnSelection(revision: try #require(state.contextRevision))
            selection.modelID = profile.id
            selection.connectionID = route.connectionID
            selection.credentialRevision = route.credentialRevision
            selection.preferenceRevision = state.app.settings.preferenceRevision
            selection.lookup = true
            // The v1 fixture has a real local lookup grant but no team
            // selection. Only the old writer could infer a team from it.
            selection.subagents = grant == .oldLocal ? nil : true
            if !grant.legacy { selection.sharedSubagentInput = SharedSubagentInput(text) }
            input = NewMessage(text: text, modelID: profile.id, approveCloud: grant.remote,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection,
                expectedRoute: route, requestID: UUID())
        }

        func stage(_ stage: Stage, grant: Grant) async throws -> UUID {
            _ = try await service.message(in: chat, input: input, deviceID: sender)
            let store = service.store
            let accepted = await store.snapshot()
            let id = try #require(accepted.runs.first?.id)
            let pin = try #require(accepted.context.requests[id])
            try #require(pin.basisVersion == grant.version && pin.permitsSubagents)
            try #require(pin.basis?.subagentVersion == SubagentGrant.version)
            try #require((pin.selection?.sharedSubagentInput != nil) == !grant.legacy)
            if stage == .queued { return id }
            let claim = try #require(try await store.claimQueuedReply())
            if stage == .claimed { return id }
            if stage != .progressOnly {
                try await store.update { state in
                    let call = UUID()
                    if let reviewer = claim.reviewModelID {
                        try state.reserveCall(call, for: claim, purpose: .review, modelID: reviewer, reviewing: .lookup)
                    } else {
                        try state.reserveCall(call, for: claim, purpose: .lookup, modelID: model.id)
                    }
                    state.context.calls[call]?.dispatchedAt = .now
                    if stage != .dispatched {
                        let result = CallResult(id: call, output: .init(text: "plan", inputTokens: 7, outputTokens: 2))
                        let received = state.receive(result, for: claim.owner)
                        try #require(received)
                    }
                    state.revise()
                }
            }
            if stage == .dispatched { return id }
            let child = SubagentProgress(id: UUID(), ordinal: 1, local: !grant.remote, source: .message)
            try await store.updateSubagent(claim, event: .spawn([child]))
            try await store.updateSubagent(claim, event: .start(child.id))
            if stage == .progressOnly {
                // A prior host stopped after journaling the worker, before a
                // provider reservation. A receipt-only guard misses this case.
                try await store.update { state in
                    try state.stopReply(claim, status: .waiting, reason: ServerState.interruptedReplyReason)
                }
                return id
            }
            try await store.update { state in
                let call = UUID()
                let dispatch = SubagentDispatch(id: child.id, round: 1, digest: String(repeating: "a", count: 64))
                try state.reserveCall(call, for: claim, purpose: .lookup, modelID: model.id, subagent: dispatch)
                state.context.calls[call]?.dispatchedAt = .now
                if stage == .completed {
                    let result = CallResult(id: call, output: .init(text: "report", inputTokens: 9, outputTokens: 3))
                    let received = state.receive(result, for: claim.owner)
                    try #require(received)
                }
                state.revise()
            }
            if stage == .revoked {
                _ = try await service.revoke(sender, deviceID: owner)
            } else {
                try await store.updateSubagent(claim, event: .finish(child.id, .completed))
                try await store.update { state in
                    let result = CallResult(id: UUID(), output: .init(text: SharedRecoveryTests.answer,
                                                                      inputTokens: 12, outputTokens: 5))
                    try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: model.id)
                    state.context.calls[result.id]?.dispatchedAt = .now
                    var trace = ContextTrace()
                    trace.restricted = true
                    trace.approved = grant.remote
                    try state.completeReply(claim, model: model, result: result, trace: trace)
                }
            }
            return id
        }
    }

    @Test(arguments: [false, true])
    func neitherWordingNorLocalLookupGrantsATeam(_ lookup: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await Fixture(root, grant: .oldLocal)
        var input = fixture.input
        if !lookup { input.selection = nil }
        try #require(!SharedSubagentGrant.allowReplay)
        _ = try await fixture.service.message(in: fixture.chat, input: input, deviceID: fixture.sender)
        let snapshot = await fixture.service.store.snapshot()
        let id = try #require(snapshot.runs.first?.id)
        let pin = try #require(snapshot.context.requests[id])
        #expect(pin.basisVersion == 1 && pin.selection?.subagents == nil)
        #expect((pin.selection?.lookup == true) == lookup)
        #expect(pin.basis?.defaultTools == true && pin.explicitLookup(local: true))
        #expect(throws: StorageError.self) { try pin.checkTeamInput(input.text, local: true) }
        #expect(pin.basis?.subagentVersion == nil && !pin.permitsSubagents)
        #expect(snapshot.context.calls.isEmpty)
    }

    @Test(arguments: Grant.allCases, Stage.allCases)
    func reopeningPreservesHistoryWithoutReplayingWork(_ grant: Grant, _ stage: Stage) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await Fixture(root, grant: grant)
        let id = try await SharedSubagentGrant.$allowReplay.withValue(grant.legacy) {
            try await fixture.stage(stage, grant: grant)
        }
        try #require(!SharedSubagentGrant.allowReplay)
        let prior = await fixture.service.store.snapshot()
        if stage == .progressOnly {
            try #require(prior.context.calls.isEmpty)
            let page = try await fixture.service.taskProgress(id, after: 0, deviceID: fixture.owner)
            let wait = try #require(page.summary)
            try #require(wait.status == .waiting)
            await #expect(throws: Abort.self) {
                try await fixture.service.resumeTask(id, after: wait.sequence, deviceID: fixture.owner)
            }
        }
        let reopened = try await Self.open(fixture.service.host)
        let state = await reopened.store.snapshot()
        let pin = try #require(state.context.requests[id])
        try pin.validateFormat()
        try state.validateSubagentCalls()
        #expect(pin.basisVersion == grant.version)
        #expect(pin.basis?.selectionDigest == prior.context.requests[id]?.basis?.selectionDigest)
        #expect(Set(state.context.calls.keys) == Set(prior.context.calls.keys))
        if grant.legacy { #expect(!pin.permitsSubagents) }
        let page = try await reopened.taskProgress(id, after: 0, deviceID: fixture.owner)
        let last = try #require(page.summary)
        if stage == .revoked {
            #expect(last.status == .cancelled && last.subagents?.first?.stage == .cancelled)
            #expect(state.subagentCalls(id) == 1)
            await #expect(throws: Abort.self) {
                try await reopened.message(in: fixture.chat, input: fixture.input, deviceID: fixture.sender)
            }
        } else {
            // Lost acknowledgement: the exact submission only returns its original receipt.
            _ = try await reopened.message(in: fixture.chat, input: fixture.input, deviceID: fixture.sender)
            var edited = fixture.input
            edited.expectedRoute = nil
            let changed = edited
            await #expect(throws: Abort.self) {
                try await reopened.message(in: fixture.chat, input: changed, deviceID: fixture.sender)
            }
        }
        let replay = await reopened.store.snapshot()
        #expect(replay.runs.map(\.id) == [id])
        #expect(Set(replay.context.calls.keys) == Set(state.context.calls.keys))
        if !grant.legacy && (stage == .queued || stage == .claimed) {
            try #require(pin.permitsSubagents && pin.selection?.sharedSubagentInput?.matches(Self.question) == true)
            if stage == .claimed {
                try #require(last.status == .waiting)
                _ = try await reopened.resumeTask(id, after: last.sequence, deviceID: fixture.owner)
            } else { try #require(last.status == .queued) }
            let active = try #require(try await reopened.store.claimQueuedReply())
            #expect(active.run.id == id && active.owner.attemptID != pin.attemptID)
            try active.validate(in: await reopened.store.snapshot(), model: fixture.model)
            return
        }
        if stage == .completed {
            #expect(last.status == .completed && last.subagents?.first?.stage == .completed)
            #expect(state.subagentCalls(id) == 1 && state.context.calls.count == 3)
            #expect(state.context.calls.values.allSatisfy { $0.receivedAt != nil })
            #expect(state.app.chats.first?.messages.map(\.text) == [Self.question, Self.answer])
        } else if stage != .revoked {
            #expect(last.status == .failed)
            #expect(state.runs.first?.summary().error == RunSummary.reselectForNewMessage)
            if stage == .progressOnly { #expect(last.subagents?.first?.stage == .cancelled) }
        }
        await #expect(throws: Abort.self) {
            try await reopened.resumeTask(id, after: last.sequence, deviceID: fixture.owner)
        }
        #expect(try await reopened.store.claimQueuedReply() == nil)
    }

    @Test func unreturnedLocalReviewAloneSpendsTheGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await Fixture(root, grant: .cloud, review: true)
        let id = try await fixture.stage(.dispatched, grant: .cloud)
        let reopened = try await Self.open(fixture.service.host)
        let state = await reopened.store.snapshot()
        try #require(state.context.calls.count == 1)
        let call = try #require(state.context.calls.values.first)
        #expect(call.taskID == id && call.purpose == .review && call.receivedAt == nil)
        #expect(state.runs.first?.status == .failed)
        #expect(try await reopened.store.claimQueuedReply() == nil)
    }
}
#endif
