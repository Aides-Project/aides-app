#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// Same question and final answer for every run. Only the original review
/// and the dispatch records distinguish an unused grant from a used one.
struct SubtaskDispatchProjectionTests {
    enum Path: CaseIterable, Sendable {
        case direct, worker, legacy, noGrant

        var continuing: Bool { self == .direct || self == .worker }
    }

    private static let question = "Check timing. The north team proposed early delivery. Explain which date remains uncertain."
    private static let answer = "Early delivery was proposed, but no date was confirmed."

    private actor Provider {
        private(set) var workers = 0
        private(set) var answers = 0
        private(set) var plans = 0

        func respond(_ input: ModelContext, path: Path) throws -> String {
            let rules = input.applicationInstructions
            if rules.contains("Read-only subagent") {
                workers += 1
                try #require(path == .worker && workers == 1)
                return #"{"report":"Timing remains open","quotes":["early delivery"]}"#
            }
            if rules.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
            if rules.contains("\"spawn\"") || Flagship.Frame.isLookup(rules) {
                plans += 1
                try #require(plans <= 3)
                if path == .worker {
                    try #require(rules.contains("\"spawn\""))
                    return #"{"spawn":[{"goal":"Check timing","source":"message"}]}"#
                }
                return #"{"action":"answer"}"#
            }
            answers += 1
            return SubtaskDispatchProjectionTests.answer
        }
    }

    /// Pre-field wire shape. Check v1's required fields, including the
    /// intentionally empty body inside a delta's task metadata.
    private struct LegacyTask: Decodable {
        let id: UUID
        let threadID: UUID
        let status: WorkStatus
        let instruction: String
        let approvedCloud: Bool
        let result: String?
    }
    private struct LegacySnapshot: Decodable {
        struct State: Decodable { let tasks: [LegacyTask] }
        let state: State
    }
    private struct LegacyPage: Decodable {
        struct Patch: Decodable { let task: LegacyTask? }
        struct Commit: Decodable { let patches: [Patch] }
        let commits: [Commit]
    }

    private func read(_ service: AidesService, device: UUID, claim: ClaimedReply,
                      from cursor: SyncCursor, expected: Bool?) async throws {
        let task = claim.run.id
        let snapshot = try await service.bootstrap(deviceID: device)
        let page = try await service.changes(after: cursor, deviceID: device, timeout: .zero)
        try #require(!page.reset && !page.hasMore)
        let snapshotBytes = try AppJSON.encoder().encode(snapshot)
        let pageBytes = try AppJSON.encoder().encode(page)
        let decoder = AppJSON.decoder()
        // ServerClient accepts a turn identity only for negotiated responses.
        if ChatProjection.turnEnabled { decoder.userInfo[.negotiatedChatTurn] = true }
        let restored = try decoder.decode(SyncBootstrap.self, from: snapshotBytes)
        let delta = try decoder.decode(SyncPage.self, from: pageBytes)
        try verify(restored, delta, claim: claim, from: cursor, expected: expected)
        if expected == nil {
            #expect(!String(decoding: snapshotBytes + pageBytes, as: UTF8.self).contains("noSubtasksDispatched"))
        }
        let oldSnapshot = try AppJSON.decoder().decode(LegacySnapshot.self, from: snapshotBytes)
        let oldPage = try AppJSON.decoder().decode(LegacyPage.self, from: pageBytes)
        let oldFull = try #require(oldSnapshot.state.tasks.first { $0.id == task })
        let oldDelta = try #require(oldPage.commits.flatMap(\.patches).compactMap(\.task)
            .first { $0.id == task && $0.status == .completed })
        #expect(oldFull.threadID == claim.chatID && oldFull.status == .completed && !oldFull.approvedCloud)
        #expect(oldFull.instruction == Self.question && oldFull.result == Self.answer)
        #expect(oldDelta.threadID == claim.chatID && oldDelta.instruction.isEmpty && oldDelta.result == nil)
    }

    private func verify(_ restored: SyncBootstrap, _ delta: SyncPage, claim: ClaimedReply,
                        from cursor: SyncCursor, expected: Bool?) throws {
        let task = claim.run.id
        let summary = try #require(restored.state.tasks.first { $0.id == task })
        let message = try #require(restored.state.chats.flatMap(\.messages).first { $0.id == task })
        let patches = delta.commits.flatMap(\.patches).filter { $0.task?.id == task }
        let final = try #require(patches.first { $0.task?.status == .completed })
        let reply = try #require(final.message)
        #expect(patches.filter { $0.task?.status == .completed }.count == 1)
        #expect(patches.allSatisfy { $0.task?.status == .completed || $0.task?.noSubtasksDispatched == nil })
        #expect(summary.status == .completed && summary.noSubtasksDispatched == expected)
        #expect(final.task?.noSubtasksDispatched == expected)
        #expect(reply.id == task && reply.text == Self.answer && message.text == Self.answer)
        #expect(reply.turnIdentity == message.turnIdentity)
        if expected == true {
            let turn = try #require(reply.turnIdentity)
            #expect(turn.taskID == task && turn.attemptID == claim.owner.attemptID)
            #expect(turn.workspaceID == cursor.workspaceID && turn.originMessageID == claim.origin)
            #expect(turn.chatID == claim.chatID && summary.chatID == turn.chatID)
        }
    }

    /// In-process HTTP through the real router, bearer authentication and
    /// per-request projection. No inherited negotiation or listening socket.
    private func verifyHTTP(_ service: AidesService, claim: ClaimedReply, cursor: SyncCursor,
                            pairedBy owner: UUID) async throws {
        let invite = try await service.createInvite(deviceID: owner)
        let client = try await service.pair(code: invite.code, name: "Projection reader")
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            let base = ChatPresentationProtocol.header
            let version = ChatPresentationProtocol.version
            let turn = ChatPresentationProtocol.turnHeader
            let current = ChatPresentationProtocol.turnVersion
            let bootstrap = "/api/v1/sync/bootstrap"
            let changes = "/api/v1/sync/changes?after=" + cursor.token
            func get(_ path: String, offer: Bool, turns: [String]) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: client.token)
                if offer { headers.add(name: base, value: version) }
                for value in turns { headers.add(name: turn, value: value) }
                let request = Request(application: app, method: .GET, url: URI(string: path),
                                      headers: headers, collectedBody: ByteBuffer(), on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            let offers: [(Bool, [String])] = [
                (true, [current]), (true, []), (false, []), (false, [current]),
                (true, ["2"]), (true, [current, current]), (true, [current])
            ]
            for (offer, turns) in offers {
                let modern = offer && turns == [current] && ChatProjection.available
                func decode<T: Decodable>(_ response: Response, as type: T.Type) throws -> T {
                    try #require(response.status == .ok)
                    #expect(response.headers.first(name: .cacheControl) == "no-store")
                    #expect(response.headers[base] == (offer && ChatProjection.available ? [version] : []))
                    #expect(response.headers[turn] == (modern ? [current] : []))
                    let bytes = try #require(response.body.data)
                    let wire = String(decoding: bytes, as: UTF8.self)
                    #expect(wire.contains(#""turnIdentity""#) == modern)
                    #expect(wire.contains(#""noSubtasksDispatched""#) == modern)
                    let decoder = AppJSON.decoder()
                    if !offer || response.headers[base] != [version] {
                        decoder.userInfo[.legacyChatProjection] = true
                    } else if turns == [current], response.headers[turn] == [current] {
                        decoder.userInfo[.negotiatedChatTurn] = true
                    }
                    return try decoder.decode(type, from: bytes)
                }
                let full = try decode(try await get(bootstrap, offer: offer, turns: turns), as: SyncBootstrap.self)
                let delta = try decode(try await get(changes, offer: offer, turns: turns), as: SyncPage.self)
                try #require(!delta.reset && !delta.hasMore)
                try verify(full, delta, claim: claim, from: cursor, expected: modern ? true : nil)
                let answer = try #require(full.state.chats.flatMap(\.messages).first { $0.id == claim.run.id })
                #expect((answer.turnIdentity != nil) == modern)
            }
            _ = try await service.revoke(client.deviceID, deviceID: owner)
            for path in [bootstrap, changes] {
                let denied = try await get(path, offer: true, turns: [current])
                #expect(denied.status == .unauthorized)
                let body = String(decoding: denied.body.data ?? Data(), as: UTF8.self)
                #expect(!body.contains("noSubtasksDispatched") && !body.contains("turnIdentity"))
                #expect(!body.contains(Self.question) && !body.contains(Self.answer))
            }
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private func negativeControls(_ state: ServerState, claim: ClaimedReply, reader: UUID) throws {
        let task = claim.run.id
        let run = try #require(state.runs.first { $0.id == task })
        #expect(run.summary().noSubtasksDispatched == nil)
        #expect(state.chatState.tasks.first?.noSubtasksDispatched == nil)
        #expect(state.chatState(for: UUID()).tasks.first?.noSubtasksDispatched == nil)

        // Discard only evidence, in independent copies of the real commit.
        // No test can manufacture a grant or a positive projection here.
        var incomplete = state
        let plan = try #require(state.context.calls.first { $0.value.taskID == task && $0.value.purpose == .lookup })
        incomplete.context.calls[plan.key] = nil
        #expect(incomplete.confirmedNoSubtasksDispatched(task) == nil)
        #expect(incomplete.chatState(for: reader).tasks.first?.noSubtasksDispatched == nil)
        var uncertain = state
        uncertain.context.calls[plan.key]?.receivedAt = nil
        #expect(uncertain.confirmedNoSubtasksDispatched(task) == nil)
        #expect(uncertain.chatState(for: reader).tasks.first?.noSubtasksDispatched == nil)
        var missingCount = state
        missingCount.context.requests[task]?.teamCallCount = nil
        #expect(missingCount.confirmedNoSubtasksDispatched(task) == nil)
        #expect(missingCount.chatState(for: reader).tasks.first?.noSubtasksDispatched == nil)
        var forgotten = state
        forgotten.context.forgotten[claim.origin] = true
        #expect(forgotten.chatState(for: reader).tasks.first?.noSubtasksDispatched == nil)
        var noAttempt = state
        noAttempt.context.requests[task]?.attemptID = nil
        #expect(noAttempt.chatState(for: reader).tasks.first?.noSubtasksDispatched == nil)
        var uncommitted = state
        uncommitted.context.traces[task]?.completedAtRevision = nil
        #expect(uncommitted.chatState(for: reader).tasks.first?.noSubtasksDispatched == nil)
        var missingReply = state
        let chat = try #require(state.app.chats.firstIndex { $0.id == claim.chatID })
        missingReply.app.chats[chat].messages.removeAll { $0.id == task }
        #expect(missingReply.chatState(for: reader).tasks.first?.noSubtasksDispatched == nil)
        var hidden = state
        let index = try #require(hidden.app.chats[chat].messages.firstIndex { $0.id == task })
        // An unavailable source replaces the answer even though its host-side
        // completion, model receipts and turn identity are still intact.
        let stale = MessageBlock(id: "src1:missing:stale:summary", kind: "markdown",
                                 fallback: Self.answer, text: Self.answer)
        hidden.app.chats[chat].messages[index].presentation = MessagePresentation(blocks: [stale])
        let projected = hidden.chatState(for: reader)
        let replacement = try #require(projected.chats[chat].messages.first { $0.id == task })
        try #require(replacement.text != Self.answer)
        #expect(projected.tasks.first?.noSubtasksDispatched == nil)
    }

    @Test(arguments: Path.allCases)
    func onlyACompletedAttestedReplyIsProjected(_ path: Path) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store).library
        let initial = await store.snapshot()
        let model = try #require(initial.app.models.first { $0.kind == .mlx && $0.canRun })
        let route = try #require(ChatModelRoute(model, in: initial.app))
        var selection = TurnSelection(revision: try #require(initial.contextRevision))
        selection.modelID = route.modelID
        selection.preferenceRevision = initial.app.settings.preferenceRevision
        selection.lookup = true
        if path != .noGrant {
            selection.subagents = true
            selection.sharedSubagentInput = SharedSubagentInput(Self.question, continuing: path.continuing)
        }
        let input = NewMessage(text: Self.question, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        let cursor = try await f.service.bootstrap(deviceID: f.owner).cursor
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let task = claim.run.id
        let active = await store.snapshot()
        let pin = try #require(active.context.requests[task])
        try pin.validateFormat()
        try #require(pin.deviceID == f.peer && pin.permitsSubagents == (path != .noGrant))
        #expect(pin.continuingTeam == path.continuing)
        if path == .legacy { #expect(pin.basisVersion == 11) }
        if path.continuing { #expect(pin.basisVersion == 14) }
        #expect(active.confirmedNoSubtasksDispatched(task) == nil)
        let provider = Provider()
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, location, emit in
                try #require(request.provider == .mlx && request.context.localOnly && location.modelID == model.model)
                let text = try await provider.respond(request.context, path: path)
                await emit(text)
                return ModelOutput(text: text, inputTokens: 41, outputTokens: 12)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: .init(workspace: f.service.host.directory), useLoop: true)
        let status = await runtime.run()
        try #require(status == .completed)
        #expect(await provider.answers == 1)
        #expect(await provider.workers == (path == .worker ? 1 : 0))
        if path.continuing { #expect(await provider.plans >= 1) }
        let end = await store.snapshot()
        try end.validateSubagentCalls()
        let children = end.context.calls.values.filter { $0.taskID == task && $0.subagent?.id != nil && $0.dispatchedAt != nil }
        #expect(children.count == (path == .worker ? 1 : 0))
        let expected: Bool? = path == .direct ? true : nil
        #expect(end.confirmedNoSubtasksDispatched(task) == expected)
        try await ChatProjection.$enabled.withValue(true) {
            try await ChatProjection.$turnEnabled.withValue(true) {
                for client in [f.owner, f.peer] {
                    try await read(f.service, device: client, claim: claim, from: cursor, expected: expected)
                }
                if path == .direct { try negativeControls(end, claim: claim, reader: f.owner) }
            }
        }
        let reopened = try await AidesService(host: f.service.host)
        try await ChatProjection.$enabled.withValue(true) {
            try await ChatProjection.$turnEnabled.withValue(true) {
                for client in [f.owner, f.peer] {
                    try await read(reopened, device: client, claim: claim, from: cursor, expected: expected)
                }
            }
            try await read(reopened, device: f.owner, claim: claim, from: cursor, expected: nil)
        }
        try await read(reopened, device: f.peer, claim: claim, from: cursor, expected: nil)
        guard path == .direct else { return }
        try await verifyHTTP(reopened, claim: claim, cursor: cursor, pairedBy: f.peer)
        try await ChatProjection.$enabled.withValue(true) {
            try await ChatProjection.$turnEnabled.withValue(true) {
                // The original completion commit still exists. Re-reading it
                // must check today's reader and chat, not reuse an old flag.
                _ = try await reopened.revoke(f.owner, deviceID: f.peer)
                await #expect(throws: (any Error).self) { try await reopened.bootstrap(deviceID: f.owner) }
                await #expect(throws: (any Error).self) {
                    try await reopened.changes(after: cursor, deviceID: f.owner, timeout: .zero)
                }
                try await read(reopened, device: f.peer, claim: claim, from: cursor, expected: true)
                let archived = try await reopened.archive(id: f.chat.id, report: nil, deviceID: f.peer)
                #expect(archived.tasks.first?.noSubtasksDispatched == nil)
                try await read(reopened, device: f.peer, claim: claim, from: cursor, expected: nil)
            }
        }
    }
}
#endif
