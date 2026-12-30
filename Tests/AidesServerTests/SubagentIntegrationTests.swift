#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import struct Vapor.Abort

/// The receiver sees only actual subscription bodies. An independently paired
/// client can stop work or withdraw a source while those requests are in flight.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentIntegrationTests {
    static let question = "Check Tasks and Notes. Compare their records, find shared titles and flag differences with evidence."
    enum Scenario: Sendable {
        case solo, overlap, follow, leak, cancel, peerStop, parentStop, revoke, timeout, failure, invented, recursive
        case stale, unauthorized, projected, shutdown
    }

    private actor Receiver {
        let mode: Scenario
        var host: (RealComponentFixture, ClaimedReply)?
        var waiting = Set<String>()
        var coordinated = 0
        var planned = false
        var acted = false
        nonisolated let alarm = Mutex(false)

        init(_ mode: Scenario) { self.mode = mode }

        nonisolated var clock: LookupClock {
            guard mode == .timeout else { return .init() }
            // Arm only inside the child transport. At that point the parent
            // planning timer has already joined and no sibling is in flight.
            return .init(sleep: { deadline in
                while ContinuousClock.now < deadline {
                    try Task.checkCancellation()
                    if self.alarm.withLock({ armed in
                        defer { armed = false }
                        return armed
                    }) { return }
                    try await Task.sleep(for: .milliseconds(5))
                }
            })
        }

        func prepare(_ fixture: RealComponentFixture, _ claim: ClaimedReply) {
            host = (fixture, claim)
        }

        private func plan(_ frame: Flagship.Frame, instructions: String) throws -> String {
            if planned { return #"{"action":"answer"}"# }
            planned = true
            let tasks = try #require(frame.reads.first { $0.name.contains("Tasks") })
            let notes = frame.reads.first { $0.name.contains("Notes") }
            let single = mode == .timeout || mode == .projected
            if mode == .unauthorized || mode == .projected {
                #expect(notes == nil)
            } else {
                #expect(notes != nil)
            }
            // Never assume offer order or reconstruct a handle.
            var handles = [tasks.handle]
            if !single {
                if mode == .stale || mode == .unauthorized { handles.append("not-issued") }
                else { handles.append(try #require(notes?.handle)) }
            }
            if mode == .solo {
                #expect(!instructions.contains("\"spawn\""))
                let reads = handles.map { ["op": "read_operation", "handle": $0, "input": ["limit": 2]] as [String: Any] }
                return try String(decoding: JSONSerialization.data(withJSONObject: ["requests": reads]), as: UTF8.self)
            }
            #expect(instructions.contains("\"spawn\""))
            let proposed = handles.enumerated().map { index, handle in
                ["goal": index == 0 ? "Check task records" : "Check note records",
                 "handle": handle, "input": ["limit": 2]] as [String: Any]
            }
            return try String(decoding: JSONSerialization.data(withJSONObject: ["spawn": proposed]), as: UTF8.self)
        }

        /// Count overlap by simultaneous suspended provider callbacks, not by
        /// nearby timestamps or queued work. The watchdog only detects deadlocks.
        private func wait(until condition: () -> Bool) async throws {
            let stop = ContinuousClock.now + .seconds(5)
            while !condition() {
                try Task.checkCancellation()
                guard ContinuousClock.now < stop else {
                    Issue.record("Missing concurrent request or cancellation")
                    throw ModelExecutionError.unavailable
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func bothPending() async throws {
            try await wait { waiting == ["tasks", "notes"] }
        }

        private func intervene() async throws {
            let (f, claim) = try #require(host)
            let task = claim.run.id
            switch mode {
            case .parentStop:
                _ = try await f.service.cancelTask(task, deviceID: f.peer)
            case .peerStop:
                let children = try await f.service.store.subagents(claim)
                let child = try #require(children.first { $0.ordinal == 1 && $0.stage == .running })
                _ = try await f.service.cancelSubagent(task, child: child.id,
                    input: .init(attemptID: claim.owner.attemptID, round: child.round), deviceID: f.peer)
            case .revoke:
                let snapshot = await f.service.store.snapshot()
                let id = try #require(snapshot.bindings?.first { $0.kind == .connector && $0.entry == "tasks" }?.id)
                _ = try await f.manage("remove", ["binding": .id(id)])
            default: break
            }
            acted = true
        }

        private func child(_ frame: Flagship.Frame, text: String) async throws -> String {
            #expect(frame.offers.isEmpty)
            #expect(frame.blocks.allSatisfy { $0.kind == .reference || $0.kind == .progress })
            #expect(frame.blocks.filter { $0.kind == .reference }.count == 1)
            let page = try #require(frame.pages.count == 1 ? frame.pages.first : nil)
            let titles = page.items.compactMap { $0["title"]?.text }
            #expect(page.ids.isEmpty && page.items.allSatisfy { $0.objectValue?.count == 1 })
            #expect(page.total == 3 && page.partial)
            let task = titles == ["Kite", "Cedar"]
            #expect(task || titles == ["Kite", "Lake"])
            if mode == .projected {
                #expect(task)
                return #"{"report":"Task titles checked","quotes":["Cedar"]}"#
            }
            #expect(!text.contains(task ? "Lake" : "Cedar"))
            #expect(!text.contains(task ? "NoteFinding" : "TaskFinding"))
            #expect(!text.contains(task ? "Check note records" : "Check task records"))
            if text.contains("Recheck completion") {
                #expect(mode == .follow && task && text.contains("TaskFinding"))
                return #"{"report":"RevisedFinding","quotes":["Cedar"]}"#
            }
            if mode == .timeout {
                alarm.withLock { $0 = true }
                try await wait { false }
            }
            let key = task ? "tasks" : "notes"
            waiting.insert(key)
            defer { waiting.remove(key) }
            if mode == .shutdown { try await wait { false } }
            if task {
                // Notes must report first. Keep Tasks pending until the
                // coordinator has received the independently verified result.
                if [.peerStop, .parentStop, .cancel].contains(mode) { try await wait { false } }
                if mode == .revoke { try await wait { acted } }
                else { try await wait { coordinated > 0 } }
                return #"{"report":"TaskFinding","quotes":["Cedar"]}"#
            }
            try await wait { waiting.contains("tasks") }
            switch mode {
            case .failure: throw ModelExecutionError.unavailable
            case .invented:
                // A true fact from Tasks is still a forged quote for Notes.
                return #"{"report":"InventedFinding","quotes":["Cedar"]}"#
            case .recursive:
                return #"{"spawn":[{"source":"message","goal":"ForgedNestedJob"}]}"#
            case .peerStop, .parentStop, .revoke:
                try await intervene()
            default: break
            }
            return #"{"report":"NoteFinding","quotes":["Lake"]}"#
        }

        func respond(_ body: Data) async throws -> String {
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let instructions = try #require(object["instructions"] as? String)
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let text = String(decoding: body, as: UTF8.self)
            #expect(!text.contains("InventedFinding") && !text.contains("ForgedNestedJob"))
            if mode == .projected {
                #expect(!text.contains("2027-04-02") && !text.contains("T42"))
            }
            if instructions.contains("Read-only subagent") { return try await child(frame, text: text) }
            if instructions.contains("Subagent coordinator") {
                #expect(frame.offers.isEmpty)
                coordinated += 1
                if coordinated == 1 && [.overlap, .follow, .leak, .cancel].contains(mode) {
                    #expect(waiting == ["tasks"])
                    #expect(text.contains("NoteFinding") && !text.contains("TaskFinding"))
                    if mode == .follow || mode == .leak { return #"{"action":"review"}"# }
                    return mode == .cancel ? #"{"cancel":[1]}"# : #"{"action":"wait"}"#
                }
                if coordinated == 2 && mode == .leak {
                    return #"{"follow":[{"id":1,"goal":"Check Lake and NoteFinding"}]}"#
                }
                if coordinated == 2 && mode == .follow {
                    #expect(text.contains("NoteFinding") && text.contains("TaskFinding"))
                    return #"{"follow":[{"id":1,"goal":"Recheck completion"}]}"#
                }
                return #"{"action":"wait"}"#
            }
            if !frame.reads.isEmpty { return try plan(frame, instructions: instructions) }
            if Flagship.Frame.isLookup(instructions) { return #"{"action":"answer"}"# }
            if mode == .stale || mode == .unauthorized { return "Need a valid selection." }
            if mode == .projected {
                let titles = frame.pages.flatMap(\.items).compactMap { $0["title"]?.text }
                #expect(titles == ["Kite", "Cedar"])
                return titles.joined(separator: ", ")
            }
            if mode == .overlap || mode == .follow {
                #expect(text.contains(mode == .follow ? "RevisedFinding" : "TaskFinding"))
                #expect(text.contains("NoteFinding"))
            }
            if [.failure, .invented, .recursive].contains(mode) {
                #expect(text.contains("TaskFinding") && !text.contains("NoteFinding"))
            }
            if mode == .peerStop || mode == .cancel {
                #expect(!text.contains("TaskFinding") && text.contains("NoteFinding"))
            }
            // Synthesize from the final wire's original pages, never from a
            // private receipt, agreement between reports or a fixture label.
            let titles = frame.pages.flatMap(\.items).compactMap { $0["title"]?.text }.sorted()
            return titles.isEmpty ? "No usable evidence." : titles.joined(separator: ", ")
        }
    }

    private func exercise(_ scenario: Scenario, singleAuthorizedList: Bool = false) async throws -> SubagentFixture.Report {
        let receiver = Receiver(scenario)
        let question = scenario == .projected ? Flagship.Question.directCap.text(.tasks)
            : (singleAuthorizedList ? "Check Tasks." : Self.question)
        let grants = scenario == .unauthorized || scenario == .projected ? "tasks" : "both"
        let result = try await SubagentFixture.run(question, grants: grants, solo: scenario == .solo,
            clock: receiver.clock, setup: { await receiver.prepare($0, $1) }) { try await receiver.respond($0) }
        let planned = await receiver.planned
        // The same one-list grant yields the same menu for both wordings.
        // The proposed second handle must fail before either read.
        #expect(planned)
        if [.peerStop, .parentStop, .revoke].contains(scenario) { #expect(await receiver.acted) }
        #expect(result.calls.filter { $0.subagent != nil }.count <= SubagentDispatch.callsPerRun)
        #expect(result.calls.filter { $0.purpose == .lookup && $0.subagent == nil }.count <= LookupLimits.callsPerRun)
        #expect(result.calls.allSatisfy { $0.taskID == result.taskID })
        if result.status == .completed {
            let trace = try #require(result.snapshot.context.traces[result.taskID])
            #expect(trace.calls == result.calls.count)
            #expect(trace.inputTokens == result.calls.compactMap(\.inputTokens).reduce(0, +))
            #expect(result.snapshot.app.metrics.requests == result.calls.filter { $0.receivedAt != nil }.count)
        }
        #expect(result.events.allSatisfy { event in
            event.taskID == result.taskID && (event.subagents.map { SubagentProgress.valid($0, status: event.status) } ?? true)
        })
        let events = String(decoding: try AppJSON.encoder().encode(result.events), as: UTF8.self)
        #expect(!events.contains("Finding") && !events.contains("Cedar") && !events.contains("Check task records"))
        return result
    }

    @Test func sameQuestionWithAndWithoutDelegation() async throws {
        let solo = try await exercise(.solo)
        let team = try await exercise(.overlap)
        for result in [solo, team] {
            #expect(result.status == .completed)
            #expect(result.receipts.map(\.package).sorted() == ["notes", "tasks"])
            #expect(result.answer == "Cedar, Kite, Kite, Lake")
            #expect(result.calls.allSatisfy { $0.receivedAt != nil })
            #expect(result.calls.filter { $0.purpose == .reply }.count == 1)
        }
        #expect(solo.calls.allSatisfy { $0.subagent == nil })
        #expect(solo.events.allSatisfy { $0.subagents == nil })
        let progress = team.events.compactMap(\.subagents)
        #expect(progress.contains { $0.map(\.stage) == [.running, .running] })
        #expect(progress.contains { $0.map(\.stage) == [.running, .completed] })
        let children = try #require(progress.last)
        #expect(children.map(\.source) == [.tasks, .notes])
        #expect(children.map(\.stage) == [.completed, .completed])
        #expect(children.allSatisfy { !$0.local })
        #expect(team.calls.compactMap(\.subagent).filter { $0.id == nil }.count == 1)
        let jobs = team.calls.compactMap { $0.subagent?.id }
        #expect(Set(jobs) == Set(children.map(\.id)) && jobs.count == 2)
    }

    @Test func coordinatorCannotCopyASiblingFindingIntoAFollowUp() async throws {
        let result = try await exercise(.leak)
        let rows = try #require(result.events.last?.subagents)
        #expect(rows.map(\.round) == [1, 1])
        #expect(result.calls.compactMap { $0.subagent?.id }.count == 2)
        #expect(result.status == .completed)
    }

    @Test func correctionRetainsIdentityAndDoesNotReadAgain() async throws {
        let result = try await exercise(.follow)
        let children = try #require(result.events.last?.subagents)
        #expect(children.map(\.round) == [2, 1])
        #expect(children.map(\.stage) == [.completed, .completed])
        let calls = result.calls.compactMap(\.subagent).filter { $0.id == children.first?.id }
        #expect(calls.map(\.round).sorted() == [1, 2])
        #expect(Set(calls.map(\.digest)).count == 2)
        #expect(result.receipts.count == 2 && result.status == .completed)
    }

    @Test(arguments: [Scenario.cancel, .peerStop, .failure, .invented, .recursive, .timeout])
    func independentFailureOrCancellation(_ scenario: Scenario) async throws {
        let result = try await exercise(scenario)
        let children = try #require(result.events.last?.subagents)
        let expected: [SubagentProgress.Stage] = switch scenario {
        case .cancel, .peerStop: [.cancelled, .completed]
        case .timeout: [.timedOut]
        default: [.completed, .failed]
        }
        #expect(children.map(\.stage) == expected)
        if scenario == .failure { #expect(children.last?.failure == .request) }
        if scenario == .invented { #expect(children.last?.failure == .unverified) }
        if scenario == .peerStop || scenario == .cancel { #expect(children.first?.sentToCloud == true) }
        #expect(result.calls.compactMap { $0.subagent?.id }.count == expected.count)
        #expect(result.status == .completed && result.answer != nil)
    }

    @Test(arguments: [Scenario.parentStop, .revoke])
    func invalidatedParentDoesNotSynthesize(_ scenario: Scenario) async throws {
        let result = try await exercise(scenario)
        #expect(result.status != .completed && result.answer == nil)
        #expect(result.calls.allSatisfy { $0.purpose != .reply })
        #expect(result.events.last?.subagents?.allSatisfy(\.isFinished) == true)
        if scenario == .parentStop { #expect(result.events.last?.status == .cancelled) }
        #expect(result.snapshot.agentReceipts(result.taskID).allSatisfy { $0.1["status"] != .string("excerpt") })
    }

    @Test(arguments: [Scenario.stale, .unauthorized])
    func invalidBatchCannotStartOneSibling(_ scenario: Scenario) async throws {
        let result = try await exercise(scenario)
        #expect(result.calls.allSatisfy { $0.subagent == nil })
        #expect(result.events.allSatisfy { $0.subagents == nil })
        #expect(result.receipts.isEmpty)
    }

    @Test func oneIssuedHandleCannotAuthorizeAnExtraSibling() async throws {
        // A single list has a valid handle even if the question is shorter.
        let result = try await exercise(.unauthorized, singleAuthorizedList: true)
        #expect(result.calls.contains { $0.purpose == .lookup })
        #expect(result.calls.allSatisfy { $0.subagent == nil })
        #expect(result.events.allSatisfy { $0.subagents == nil })
        #expect(result.receipts.isEmpty)
    }

    @Test func projectionAppliesToEveryDispatch() async throws {
        let result = try await exercise(.projected)
        #expect(result.status == .completed && result.answer == "Kite, Cedar")
        #expect(result.events.last?.subagents?.map(\.stage) == [.completed])
    }

    @Test func shutdownReopensOriginalReceiptsWithoutReplayingUncertainCalls() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { f in
            let (claim, _, _) = try await SubagentFixture.submit(Self.question, fixture: f)
            let id = claim.run.id
            let receiver = Receiver(.shutdown)
            let requests = Mutex(0)
            let client = ModelClient(exchange: { _ in
                Issue.record("Unexpected non-streaming handoff")
                throw ModelExecutionError.unavailable
            }, exchangeLines: { request, receive in
                requests.withLock { $0 += 1 }
                let body = try #require(request.httpBody)
                let response = try await receiver.respond(body)
                try Task.checkCancellation()
                var bytes = 0
                for line in try HomeResearchReceiverTests.ProviderReply.text.events(answer: response) {
                    try await receive(line)
                    bytes += line.count
                }
                return bytes
            })
            let service = f.service
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: client)
            let first = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                     registry: f.registry, useLoop: true)
            // Stop the worker without sending user cancellation. A clean join
            // before reopening ensures no live worker shares the recovered DB.
            let before = try await withThrowingTaskGroup(of: WorkStatus.self) { group in
                group.addTask { await first.run() }
                try await receiver.bothPending()
                let snapshot = await f.service.store.snapshot()
                group.cancelAll()
                let status = try await group.next()
                #expect(status == .cancelled)
                return snapshot
            }
            try #require(before.context.requests[id]?.basisVersion == 11 && before.retryRequiresNewMessage(id))
            let calls = before.context.calls
            let pending = calls.filter { $0.value.subagent?.id != nil }
            try #require(calls.count == 3 && pending.count == 2 && requests.withLock { $0 } == 3)
            try #require(calls.values.allSatisfy {
                $0.taskID == id && $0.attemptID == claim.owner.attemptID &&
                    $0.purpose == .lookup && $0.dispatchedAt != nil &&
                    ($0.receivedAt == nil) == ($0.subagent?.id != nil)
            })
            let original = Set(before.agentReceipts(id).map(\.0))
            try #require(original.count == 2)

            try await ListReadProbe.$observe.withValue({ task, event in
                if task == id, case .invoking = event { Issue.record("Recovery repeated a verified list read") }
            }) {
                let reopened = try await SubscriptionBudgetTests.subscriptionHost(service.host, jobClient: client) {
                    #","context_window":65536"#
                }
                let journal = try await reopened.taskProgress(id, after: 0, deviceID: f.peer)
                let stopped = try #require(journal.summary)
                try #require(stopped.status == .failed && stopped.attemptID == claim.owner.attemptID)
                let children = try #require(stopped.subagents)
                #expect(children.map(\.stage) == [.cancelled, .cancelled])
                #expect(children.allSatisfy { $0.sentToCloud == true })
                #expect(Set(children.map(\.id)) == Set(pending.values.compactMap { $0.subagent?.id }))
                #expect(try await reopened.store.claimQueuedReply() == nil)
                do {
                    _ = try await reopened.resumeTask(id, after: stopped.sequence, deviceID: f.peer)
                    Issue.record("A dispatched shared question received a second attempt.")
                } catch let refusal as Abort {
                    #expect(refusal.status == .conflict)
                }
                #expect(try await reopened.store.claimQueuedReply() == nil)
                let final = await reopened.store.snapshot()
                #expect(final.runs.map(\.id) == [id])
                #expect(final.runs.first?.summary().error == RunSummary.reselectForNewMessage)
                #expect(final.context.requests[id]?.attemptID == claim.owner.attemptID)
                #expect(final.subagentCalls(id) == 2 && final.consumedLookups(for: id) == 1)
                #expect(Set(final.context.calls.keys) == Set(calls.keys))
                for (key, record) in calls {
                    let saved = try #require(final.context.calls[key])
                    #expect(saved.attemptID == record.attemptID && saved.subagent == record.subagent)
                    #expect(saved.dispatchedAt != nil && (saved.receivedAt == nil) == (record.receivedAt == nil))
                }
                // Termination discards private read excerpts. Durable model
                // receipts still identify the two uncertain handoffs.
                #expect(final.agentReceipts(id).isEmpty)
                #expect(original.allSatisfy { final.components.receipts[$0] == nil })
                let chat = try #require(final.chatState(for: f.peer).chats.first { $0.id == claim.chatID })
                #expect(chat.messages.map(\.role) == [.user])
                let after = try await reopened.taskProgress(id, after: 0, deviceID: f.peer)
                #expect(after.events == journal.events && after.summary == stopped)
                #expect(requests.withLock { $0 } == 3)
            }
        }
    }

    @Test func noConnectorIsRequiredForIndependentReasoning() async throws {
        let pair = try ReviewedPair.make("Check two claims independently. Compare the rates and show the arithmetic.",
                                         "North used 21 of 30 units.", "South used 20 of 24 units.")
        let result = try await SubagentFixture.runPair(pair) { body in
            let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let instructions = try #require(fields["instructions"] as? String)
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            #expect(frame.reads.isEmpty && frame.blocks.allSatisfy { $0.kind != .reference })
            let content = frame.blocks.map(\.text).joined()
            if instructions.contains("Read-only subagent") {
                let north = instructions.contains("original I1")
                let posted = String(decoding: body, as: UTF8.self)
                #expect(posted.contains(north ? "21 of 30" : "20 of 24"))
                #expect(!posted.contains(north ? "20 of 24" : "21 of 30"))
                return north ? #"{"report":"North rate 70%","quotes":["21 of 30"]}"#
                    : #"{"report":"South rate 83.3%","quotes":["20 of 24"]}"#
            }
            if instructions.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
            if instructions.contains("\"spawn\"") {
                return ReviewedPair.plan
            }
            #expect(content.contains("North rate 70%") && content.contains("South rate 83.3%"))
            return "South 20/24 exceeds north 21/30."
        }
        #expect(result.status == .completed && result.answer == "South 20/24 exceeds north 21/30.")
        #expect(result.receipts.isEmpty)
        #expect(result.events.last?.subagents?.map(\.source) == [.message, .message])
        #expect(result.events.last?.subagents?.map(\.stage) == [.completed, .completed])
    }

    @Test func lookupConsentAloneCannotDelegateEvenWhenTheProviderTries() async throws {
        let result = try await SubagentFixture.run(Self.question, solo: true) { body in
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            if !frame.reads.isEmpty { return #"{"spawn":[{"goal":"Review","source":"message"}]}"# }
            return "Cannot delegate."
        }
        #expect(result.calls.allSatisfy { $0.subagent == nil })
        #expect(result.events.allSatisfy { $0.subagents == nil })
    }

    @Test(arguments: ["Translate “Good morning” into French.",
                      "请把「今天下午三点开会，会议室在二楼，记得带电脑和充电器。」翻译成英语。"])
    func directSelectionAndReviewAreSeparateFromQuotedInstructions(_ question: String) async throws {
        let result = try await SubagentFixture.observe(question, grants: "none", solo: true,
                                                        clock: .init(), noLookup: true, messageOnly: true) { _, _ in .text("Translation") }
        #expect(result.calls.map(\.purpose) == [.reply])
        #expect(result.status == .completed && result.receipts.isEmpty)
        try await plannerChoosesSolo(question)
    }

    private func plannerChoosesSolo(_ question: String) async throws {
        let result = try await SubagentFixture.run(question, grants: "none") { body in
            let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(fields["instructions"] as? String)
            if Flagship.Frame.isLookup(rules) {
                #expect(rules.contains("\"spawn\""))
                return #"{"action":"answer"}"#
            }
            #expect(!rules.contains("Read-only subagent"))
            return "Hi!"
        }
        #expect(result.status == .completed && result.answer == "Hi!")
        #expect(result.calls.map(\.purpose) == [.lookup, .reply])
        #expect(result.receipts.isEmpty && result.events.allSatisfy { $0.subagents == nil })
    }

    @Test(arguments: ["Hello", "What is 12 + 8?", "计算 13 × 81"])
    func approvedTeamCanChooseNotToDelegate(_ question: String) async throws {
        try await plannerChoosesSolo(question)
    }
}
#endif
