#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import struct Vapor.Abort

/// Local review fixtures use synthetic configs and a callback. The list tests
/// use exactly the two mirror packages consumed by SubagentPagingTests.
@Suite(.serialized)
struct SubagentRaceRegressionTests {
    // Cancel from the first state acquisition *after* the controller has
    // checked that the row is live, before any component can be invoked.
    // The ordinary grant and parent remain valid throughout this test.
    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [false, true])
    func stopWinsBeforeReadDispatch(_ onContinuation: Bool) async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { f in
            let question = Flagship.Question.directPages.text(.tasks)
            let (claim, _, _) = try await SubagentFixture.submit(question, fixture: f, grants: "tasks")
            let store = f.service.store
            let state = await store.snapshot()
            let model = try #require(state.replyProfile(for: claim.run))
            let pin = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
            let live: @Sendable () async -> ServerState = { await store.snapshot() }
            var turn = try await TurnSession(pin, latest: live, work: claim.run, model: model,
                registry: f.registry, base: base, componentStore: store, componentHost: f.service.host)
            turn.allowsDelegation = true
            _ = try turn.prepareLookup(model: model)
            let offer = try #require(turn.offers.first { $0.op == "read_operation" })
            let proposal = #"{"spawn":[{"goal":"Verify coverage","handle":"\#(offer.handle)","input":{"limit":2}}]}"#
            let jobs = try #require(try turn.proposedJobs(proposal))
            let stopped = Mutex(false)
            let stopAtBarrier: @Sendable () async -> ServerState = {
                do {
                    let rows = try await store.subagents(claim)
                    if let row = rows.first, !row.isFinished {
                        let existing = await store.snapshot().agentReceipts(claim.run.id).count
                        #expect(existing == (onContinuation ? 1 : 0))
                        _ = try await f.service.cancelSubagent(claim.run.id, child: row.id,
                            input: .init(attemptID: claim.owner.attemptID, round: row.round), deviceID: f.peer)
                        stopped.withLock { $0 = true }
                    }
                } catch { Issue.record("Cancellation failed: \(error)") }
                return await store.snapshot()
            }
            do {
                if onContinuation {
                    let batch = try await turn.delegate(jobs, latest: live, claim: claim)
                    var job = try #require(batch.first)
                    try #require(job.mayReadNext)
                    let started = try await store.updateSubagent(claim, event: .start(job.progress.id))
                    job.progress = try #require(started.first)
                    job.requestedPage = true
                    let page = try await turn.readNext(for: job, claim: claim, latest: stopAtBarrier)
                    #expect(page == nil)
                } else {
                    _ = try await turn.delegate(jobs, latest: stopAtBarrier, claim: claim)
                }
            } catch is ObsoleteAttempt {
                // A cancelled child may unwind its private proposal.
            }
            try #require(stopped.withLock { $0 })
            #expect(try await store.subagents(claim).map(\.stage) == [.cancelled])
            #expect(await store.snapshot().agentReceipts(claim.run.id).count == (onContinuation ? 1 : 0))
            let final = try turn.plan(.reply, model: model)
            let material = final.input.blocks.filter { $0.kind == .reference }.map(\.text).joined()
            #expect(!material.contains("Pine"))
            #expect(material.contains("Cedar") == onContinuation)
        }
    }

    // A shared first receipt does not entitle a second call to the underlying
    // component. It should also not leave the second reader arbitrarily failed.
    @Test(.enabled(if: RealComponentFixture.enabled))
    func identicalNextPagesReuseOneCheckedContinuation() async throws {
        let result = try await SubagentFixture.run(Flagship.Question.directPages.text(.tasks), grants: "tasks") { body in
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let root = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let prompt = try #require(root["instructions"] as? String)
            if let offer = frame.reads.first {
                let jobs = ["Verify coverage", "Check for duplicates"].map {
                    ["goal": $0, "handle": offer.handle, "input": ["limit": 2]] as [String: Any]
                }
                return String(decoding: try JSONSerialization.data(withJSONObject: ["spawn": jobs]), as: UTF8.self)
            }
            if prompt.contains("Read-only subagent") {
                if frame.titleReferences == [["Kite", "Cedar"]] {
                    try #require(prompt.contains(#"{"read":"next"}"#))
                    return #"{"read":"next"}"#
                }
                #expect(frame.titleReferences == [["Kite", "Cedar"], ["Pine"]])
                return #"{"report":"Last title verified","quotes":["Pine"]}"#
            }
            if prompt.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
            return frame.titleReferences.flatMap { $0 }.joined(separator: ", ")
        }
        #expect(result.status == .completed)
        #expect(result.answer == "Kite, Cedar, Pine")
        #expect(result.receipts.count == 2)
        let rows = try #require(result.events.last?.subagents)
        #expect(rows.map(\.stage) == [.completed, .completed])
        #expect(rows.map(\.round) == [2, 2])
        #expect(result.calls.filter { $0.subagent?.id != nil }.count == 4)
    }

    // The child has received its answer but has not yet published it. The
    // confirmed amendment wins at exactly the last store transition.
    @Test func amendBeforePublishingDoesNotExpireTheLiveOwner() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let message = NewMessage(text: "Compare two delivery plans.", modelID: f.model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: message, deviceID: f.owner)
        let claim = try #require(try await store.claimQueuedReply())
        try #require(await store.snapshot().context.requests[claim.run.id]?.permitsSubagents == true)
        let job = SubagentProgress(id: UUID(), ordinal: 1, local: true, source: .message)
        try await store.updateSubagent(claim, event: .spawn([job]))
        try await store.updateSubagent(claim, event: .start(job.id))
        try await f.sendFollowUp(to: claim, mode: .steer, "Use one short sentence instead.")
        let latest = await store.snapshot()
        _ = try claim.index(in: latest)
        try #require(latest.context.requests[claim.run.id]?.steering.sequence == 1)
        await #expect(throws: SteeringChanged.self) {
            try await store.updateSubagent(claim, event: .finish(job.id, .completed))
        }
        try await store.updateSubagent(claim, event: .finish(job.id, .cancelled))
    }

    // The coordinator can see both reports, but cannot relay a Notes-only
    // quotation to Tasks by copying it into a follow-up goal.
    @Test(.enabled(if: RealComponentFixture.enabled))
    func followCannotSmuggleSiblingEvidenceThroughItsGoal() async throws {
        let attempted = Mutex(false)
        let result = try await SubagentFixture.run(SubagentIntegrationTests.question) { body in
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let root = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let prompt = try #require(root["instructions"] as? String)
            let text = String(decoding: body, as: UTF8.self)
            if !frame.reads.isEmpty {
                let handles = try ["Tasks", "Notes"].map { label in
                    try #require(frame.reads.first { $0.name.contains(label) }).handle
                }
                let jobs = handles.enumerated().map { ordinal, handle in
                    ["goal": ordinal == 0 ? "Check task records" : "Check note records",
                     "handle": handle, "input": ["limit": 2]] as [String: Any]
                }
                return String(decoding: try JSONSerialization.data(withJSONObject: ["spawn": jobs]), as: UTF8.self)
            }
            if prompt.contains("Read-only subagent") {
                if text.contains("Cedar") {
                    #expect(!text.contains("Lake"))
                    return #"{"report":"TasksFound","quotes":["Cedar"]}"#
                }
                return #"{"report":"NotesFound","quotes":["Lake"]}"#
            }
            if prompt.contains("Subagent coordinator") {
                guard text.contains("TasksFound"), text.contains("NotesFound") else { return #"{"action":"review"}"# }
                attempted.withLock { $0 = true }
                return #"{"follow":[{"id":1,"goal":"Check whether Lake was missed"}]}"#
            }
            return "The first two rows share Kite."
        }
        #expect(attempted.withLock { $0 })
        #expect(result.status == .completed)
        #expect(result.receipts.count == 2)
    }

    // Any accepted change of goal should invalidate both the old worker
    // and the old coordinator, without waiting for the 35-second watchdog.
    @Test(arguments: [false, true])
    func steerWhileLookupSuspended(_ duringCoordination: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let question = """
        Compare the assumptions behind these alternatives and explain how the choice could be checked against the evidence.
        Verify the claim about the north team planning an early delivery and the south team requesting additional time.
        Report strengths and limitations in separate paragraphs.
        """
        let message = NewMessage(text: question, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: message, deviceID: f.owner)
        let claim = try #require(try await store.claimQueuedReply())
        try #require(await store.snapshot().context.requests[claim.run.id]?.permitsSubagents == true)
        let update = "Use one short sentence instead."
        let interrupted = Mutex(false)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, _ in
                let context = request.context
                let prompt = context.applicationInstructions
                let output: String
                if prompt.contains("\"spawn\"") {
                    output = #"{"spawn":[{"goal":"Check timing","source":"message"}]}"#
                } else if prompt.contains("Read-only subagent") && duringCoordination {
                    output = #"{"report":"SupersededFinding","quotes":["early delivery"]}"#
                } else if prompt.contains(duringCoordination ? "Subagent coordinator" : "Read-only subagent") {
                    // A refused amendment is neither consumed nor delivered,
                    // and cannot retract calls already handed to the model.
                    let before = await store.snapshot()
                    let sent = before.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
                    try #require(sent.count == (duringCoordination ? 3 : 2))
                    do {
                        try await f.sendFollowUp(to: claim, mode: .steer,
                            "Before the writer gets the draft, redact this note. PrivateMemoQ9.")
                        Issue.record("A paired device introduced a restricted update.")
                    } catch let denied as Abort {
                        try #require(denied.status == .badRequest && denied.reason == TurnOmission.audienceNotice)
                    }
                    let current = await store.snapshot()
                    #expect(current.context.requests[claim.run.id]?.steering.sequence == 0)
                    #expect(current.context.calls.count == before.context.calls.count)
                    try await f.sendFollowUp(to: claim, mode: .steer, update)
                    do {
                        try await Task.sleep(for: .seconds(3))
                        Issue.record("Superseded lookup still active after the accepted amendment")
                    } catch is CancellationError {
                        interrupted.withLock { $0 = true }
                        throw CancellationError()
                    }
                    output = #"{"action":"wait"}"#
                } else {
                    #expect(context.userUpdates == [update])
                    let delivered = try context.reviewableText()
                    #expect(!delivered.contains("PrivateMemoQ9"))
                    #expect(!context.blocks.contains { $0.text.contains("SupersededFinding") })
                    output = "The delivery dates are uncertain."
                }
                return ModelOutput(text: output, inputTokens: 12, outputTokens: 5)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library.library, client: client)
        let result = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: f.service.host.directory), useLoop: true).run()
        #expect(result == .completed)
        #expect(interrupted.withLock { $0 })
        let state = await store.snapshot()
        #expect(state.chatState(for: f.peer).chatFollowUps.map(\.status) == [.applied])
        #expect(state.app.chats.first?.messages.last?.text == "The delivery dates are uncertain.")
        #expect(state.subagentCalls(claim.run.id) == (duringCoordination ? 2 : 1))
        let saved = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        #expect(saved.context.calls.count == state.context.calls.count)
        #expect(saved.chatState(for: f.peer).chatFollowUps.map(\.text) == [update])
        #expect(saved.runs.first(where: { $0.id == claim.run.id })?.status == .completed)
    }
}
#endif
