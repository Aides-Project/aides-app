#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Real admission, transport encoding and SQLite recovery. No component mirror,
/// remote provider, account, model or previously existing workspace.
@Suite(.serialized)
struct ScopedInlineTests {
    private static let conditions = [
        "Check the Orchid41 discount.",
        "Check the Sycamore82 surcharge.",
        "Compare each total against the shared Cobalt56 ceiling.",
        "Give the comparison in one Juniper73 sentence.",
        "Keep Sequoia94 as an unsent draft."
    ]
    private static let originals = ["Lark31 costs 870 credits.", "Finch62 costs 910 credits."]
    private static let findings = ["AmberResult", "CopperResult"]
    private static let answer = "Lark31 costs 40 credits less than Finch62."
    private static let withheld = "Sequoia94"
    private static let markers = ["Orchid41", "Sycamore82", "Cobalt56", "Juniper73", "Lark31", "Finch62"]
    private static let proposal = #"{"spawn":[{"source":"I2","focus":"requirements"},{"source":"I1","focus":"requirements"}]}"#

    /// Both sides cite three ranges with the maximum number of decimal digits.
    /// Signed projections, real host usage and provider wire are checked together.
    @Test(.enabled(if: RealComponentFixture.enabled),
          arguments: [415, 416, 472, 520, 546, 561, 562, 563, 564, 642, 643], [false, true])
    func compactInlineWindow(_ extra: Int, _ separate: Bool) async throws {
        let unicode = extra == 546
        let usable = extra == 561 ? 0 : (extra == 562 ? 1 : 2)
        let first = "Quote A: 123 credits." + String(repeating: " abc.", count: 22) +
            String(repeating: "x", count: extra) + (unicode ? "é雨🦉" : "")
        var draft = ComparisonDraft(question: "Compare both totals.",
                                    originals: [first, "Quote B: 127 credits."], mode: .inline)
        draft.separateChecks = separate
        draft.choices = [.checksAndMain]
        let delivery = try #require(draft.delivery)
        let question = delivery.question(for: .answer)
        let run = try await SubagentFixture.observe(question, grants: "none", solo: false,
            clock: .init(), delivery: delivery, subscriptionWindow: 4096) { data, _ in
            var request = URLRequest(url: URL(string: ChatGPTPlan.resource + "/responses")!)
            request.httpMethod = "POST"
            request.httpBody = data
            let frame = try Frame(request, route: .subscription)
            if frame.rules.contains("Inline comparison planner") {
                #expect(!separate && frame.current == delivery.question(for: .planning))
                return .text(Self.proposal)
            }
            try #require(extra <= 642)
            if frame.rules.contains("Subagent coordinator") { return .text(#"{"action":"wait"}"#) }
            if frame.rules.contains("Read-only subagent") {
                let i1 = frame.rules.contains("original I1")
                #expect(frame.current == delivery.question(for: i1 ? .first : .second))
                if usable < (i1 ? 1 : 2) { return .text(#"{"report":"BadQuote","quotes":["not in source"]}"#) }
                if !i1 { return .text(#"{"report":"OK","quotes":["credits","dits","s."]}"#) }
                return .text(unicode ? #"{"report":"OK","quotes":["é","雨","🦉"]}"# :
                    #"{"report":"OK","quotes":["abc.x","abc.xx","abc.xxx"]}"#)
            }
            #expect(frame.current.utf8.elementsEqual(question.utf8))
            #expect(frame.rules.contains("received \(usable) of 2 usable independent reports"))
            try #require(frame.blocks.map(\.citation) == ["checks"])
            let block = frame.blocks[0]
            let input = ModelContext(applicationInstructions: frame.rules, currentMessage: .init(role: .user, text: frame.current))
                .including(frame.blocks, localOnly: false, removalOrder: [])
            let cost = try ContextPurpose.estimatedCost(input.reviewableText())
            #expect(cost <= 1536)
            if extra == 415 || extra == 563 { #expect(cost == 1536) }
            if extra == 415 {
                let rows = try frame.rows("checks")
                #expect(rows.allSatisfy { ($0["quotedUTF8Ranges"] as? [[Int]])?.count == 3 })
            } else if extra <= 563 {
                #expect(block.label.contains("zero-based UTF-8 byte ranges start:end (start included, end excluded)"))
                let offsets = unicode ? "677:679,679:682,682:686" : "127:132,127:133,127:134"
                let one = usable >= 1 ? "completed " + offsets : "failed unverified"
                let two = usable == 2 ? "completed 13:20,16:20,19:21" : "failed unverified"
                #expect(block.text == "I1 \(one)\nI2 \(two)")
            } else {
                #expect(block.label.contains("Reports and quote positions omitted"))
                #expect(block.text == "I1 completed\nI2 completed")
                if extra == 642 {
                    // The reservation must cover the longest failure pair,
                    // not just the two short successful statuses above.
                    let bound = ContextBlock(.progress, citation: "checks", label: block.label,
                                             text: "I1 failed missingSource\nI2 failed missingSource")
                    let maximal = input.including([bound], localOnly: false, removalOrder: [])
                    #expect(try ContextPurpose.estimatedCost(maximal.reviewableText()) == 1536)
                }
            }
            return .text("Verified.")
        }
        let plans = run.calls.filter { $0.purpose == .lookup && $0.subagent == nil }
        #expect(plans.count == (separate ? 0 : 1))
        if extra == 643 {
            #expect(run.status == .failed && run.calls.count == plans.count && run.answer == nil)
            #expect(run.events.allSatisfy { $0.subagents == nil })
        } else {
            #expect(run.status == .completed && run.answer == "Verified.")
            #expect(run.calls.compactMap { $0.subagent?.id }.count == 2)
            #expect(run.calls.filter { $0.purpose == .reply }.count == 1)
            #expect(run.events.last?.subagents?.filter { $0.stage == .completed }.count == usable)
        }
    }

    enum Scenario: CaseIterable, Sendable {
        case team, solo, falseEvidence, invalidPlan, revoke
        case beforeDispatch, reviewInterrupted, legacyWaitAfterPlan
        case separate, separateFailure, separateInterrupted, openedPair

        var separateChecks: Bool {
            self == .separate || self == .separateFailure || self == .separateInterrupted || self == .openedPair
        }
        var secondFailure: SubagentProgress.Failure? {
            switch self {
            case .falseEvidence: .unverified
            case .separateFailure: .request
            default: nil
            }
        }
    }

    /// Only inspect posted JSON, never the credentials or the URLRequest in diagnostics.
    private struct Frame: Sendable {
        let rules: String
        let current: String
        let blocks: [ContextBlock]
        let wire: String

        init(_ request: URLRequest, route: SubagentFixture.Route) throws {
            let stream = route == .subscription
            let body: Data
            if stream {
                try #require(request.httpMethod == "POST")
                try #require(request.url?.absoluteString == ChatGPTPlan.resource + "/responses")
                body = try #require(request.httpBody)
            } else {
                body = try SubagentAPI.body(request)
            }
            let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            try #require(fields["model"] as? String == (stream ? "gpt-example" : SubagentAPI.model))
            try #require(fields["store"] as? Bool == false)
            if stream { try #require(Set(fields.keys) == ["model", "input", "instructions", "stream", "store"]) }
            let frame = try Flagship.Frame(request, expectsStream: stream)
            let messages = try #require(fields["input"] as? [[String: Any]])
            try #require(messages.count == 1)
            try #require(messages.first?["role"] as? String == "user")
            let content = try #require(messages.first?["content"])
            if let text = content as? String {
                current = text
                try #require(frame.blocks.isEmpty)
            } else {
                let parts = try #require(content as? [[String: String]])
                try #require(parts.count == frame.blocks.count + 1)
                current = try #require(parts.last?["text"])
            }
            rules = try #require(fields["instructions"] as? String)
            blocks = frame.blocks
            wire = String(decoding: frame.roles, as: UTF8.self)
            #expect(frame.offers.isEmpty)
            #expect(!wire.contains(ScopedInlineTests.withheld) && !wire.contains("RejectedResult"))
            #expect(!wire.contains("offline-inline-fixture"))
        }

        func verify(_ question: String, exposing expected: Set<String>) {
            #expect(current.utf8.elementsEqual(question.utf8))
            for marker in ScopedInlineTests.markers {
                #expect(wire.contains(marker) == expected.contains(marker))
                #expect(!rules.contains(marker))
            }
        }

        func rows(_ citation: String) throws -> [[String: Any]] {
            try #require(blocks.map(\.citation) == [citation])
            let data = Data(blocks[0].text.utf8)
            let rows = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            try #require(rows.count == 2 && rows.compactMap { $0["source"] as? String } == ["I1", "I2"])
            return rows
        }
    }

    private actor Receiver {
        let scenario: Scenario
        let delivery: ComparisonDelivery
        let revoke: @Sendable () async throws -> Void
        private(set) var calls = [String]()

        init(_ scenario: Scenario, delivery: ComparisonDelivery, revoke: @escaping @Sendable () async throws -> Void) {
            self.scenario = scenario
            self.delivery = delivery
            self.revoke = revoke
        }

        private func wait(for name: String) async throws {
            let deadline = ContinuousClock.now + .seconds(6)
            while !calls.contains(name) {
                try Task.checkCancellation()
                try #require(ContinuousClock.now < deadline, "Missing overlapping callback: \(name)")
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func bothPending() async throws {
            try await wait(for: "I1")
            try await wait(for: "I2")
        }

        func respond(_ frame: Frame) async throws -> String {
            let answering = frame.rules.contains("Inline comparison answer")
            let checking = frame.rules.contains("Read-only subagent")
            #expect(frame.rules.contains(ComparisonGuidance.answer) == answering)
            #expect(frame.rules.contains(ComparisonGuidance.check) == (answering || checking))
            if frame.rules.contains("Inline comparison planner") {
                try #require(!scenario.separateChecks)
                try #require(calls.isEmpty && frame.blocks.isEmpty)
                calls.append("plan")
                frame.verify(delivery.question(for: .planning), exposing: [])
                if scenario == .revoke { try await revoke() }
                if scenario == .solo { return #"{"action":"answer"}"# }
                if scenario == .invalidPlan {
                    return #"{"spawn":[{"source":"I1","focus":"requirements"},{"source":"I2","goal":"Copy the other original"}]}"#
                }
                return ScopedInlineTests.proposal
            }
            try #require(scenario != .revoke && scenario != .invalidPlan)
            if frame.rules.contains("Read-only subagent") {
                try #require(frame.blocks.isEmpty)
                let first = frame.rules.contains("original I1")
                let name = first ? "I1" : "I2"
                try #require(!calls.contains(name) && frame.rules.contains(name))
                calls.append(name)
                frame.verify(delivery.question(for: first ? .first : .second), exposing: first
                    ? ["Orchid41", "Cobalt56", "Lark31"] : ["Sycamore82", "Cobalt56", "Finch62"])
                #expect(!frame.wire.contains("AmberResult") && !frame.wire.contains("CopperResult"))
                if scenario == .separateInterrupted {
                    // Suspend both real handoffs without returning a response.
                    // The test stops the worker rather than cancelling the user task.
                    try await Task.sleep(for: .seconds(15))
                    Issue.record("Interrupted worker did not cancel pending calls.")
                    throw ModelExecutionError.unavailable
                }
                if scenario == .separate {
                    // Both callbacks must overlap. Either result can arrive
                    // first, and if both settle together no poll is needed.
                    try await bothPending()
                    return first ? #"{"report":"AmberResult","quotes":["870 credits"]}"#
                        : #"{"report":"CopperResult","quotes":["910 credits"]}"#
                }
                // Hold the first callback until the other has completed and
                // the coordinator has actually received the progress update.
                if first {
                    try await wait(for: "coordinate")
                    return #"{"report":"AmberResult","quotes":["870 credits"]}"#
                }
                try await wait(for: "I1")
                if scenario == .separateFailure { throw ModelExecutionError.unavailable }
                if scenario == .falseEvidence {
                    // A shared condition is visible but not source evidence.
                    return #"{"report":"RejectedResult","quotes":["Cobalt56"]}"#
                }
                return #"{"report":"CopperResult","quotes":["910 credits"]}"#
            }
            if frame.rules.contains("Subagent coordinator") {
                frame.verify(delivery.question(for: .planning), exposing: [])
                let rows = try frame.rows("job")
                #expect(rows.allSatisfy { Set($0.keys) == ["id", "source", "status"] })
                #expect(rows.compactMap { $0["id"] as? Int } == [1, 2])
                let statuses = rows.compactMap { $0["status"] as? String }
                if scenario == .separate {
                    #expect(statuses.sorted() == ["completed", "running"])
                } else {
                    #expect(statuses == ["running", scenario.secondFailure == nil ? "completed" : "failed"])
                }
                #expect(!frame.wire.contains("AmberResult") && !frame.wire.contains("870 credits"))
                #expect(!frame.wire.contains("CopperResult") && !frame.wire.contains("910 credits"))
                calls.append("coordinate")
                return #"{"action":"wait"}"#
            }
            try #require(frame.rules.contains("Inline comparison answer"))
            calls.append("answer")
            frame.verify(delivery.question(for: .answer), exposing: Set(ScopedInlineTests.markers))
            if scenario == .solo {
                #expect(frame.blocks.isEmpty)
            } else {
                for (index, row) in try frame.rows("checks").enumerated() {
                    if index == 1, let failure = scenario.secondFailure {
                        #expect(row["status"] as? String == "failed" && row["result"] == nil)
                        #expect(row["reason"] as? String == failure.rawValue)
                        continue
                    }
                    #expect(row["status"] as? String == "completed")
                    let result = try #require(row["result"] as? [String: Any])
                    #expect(result["report"] as? String == ScopedInlineTests.findings[index])
                    let quotes = try #require(result["quotes"] as? [[String: String]])
                    #expect(quotes == [["text": index == 0 ? "870 credits" : "910 credits", "citation": "I\(index + 1)"]])
                }
            }
            return ScopedInlineTests.answer
        }
    }

    private static func open(_ host: AidesServer.Host, route: SubagentFixture.Route, window: Int = 65536) async throws -> AidesService {
        let blocked = ModelClient(exchange: { _ in throw SubagentAPI.Failure.unexpectedWire },
                                  exchangeLines: { _, _ in throw SubagentAPI.Failure.unexpectedWire })
        if route == .subscription {
            return try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: blocked) { #","context_window":\#(window)"# }
        }
        return try await AidesService(host: host, jobClient: blocked, cloudCatalog: { method, _ in
            guard method == .openAIKey else { throw SubagentAPI.Failure.invalidFixture }
            return [.init(id: SubagentAPI.model, name: "Offline inline fixture")]
        })
    }

    private static func transport(_ receiver: Receiver, route: SubagentFixture.Route) -> ModelClient {
        ModelClient(exchange: { request in
            try #require(route == .openai)
            let text = try await receiver.respond(Frame(request, route: route))
            return try SubagentAPI.Reply.text(text).payload()
        }, exchangeLines: { request, receive in
            try #require(route == .subscription)
            let text = try await receiver.respond(Frame(request, route: route))
            var bytes = 0
            for line in try HomeResearchReceiverTests.ProviderReply.text.events(answer: text) {
                try await receive(line)
                bytes += line.count
            }
            return bytes
        })
    }

    @Test(.timeLimit(.minutes(1)), arguments: [SubagentFixture.Route.subscription, .openai], Scenario.allCases)
    func scopedInline(_ route: SubagentFixture.Route, _ scenario: Scenario) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: [
            "AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path
        ])
        let service = try await Self.open(host, route: route)
        let owner = try await service.pair(code: host.createInvite(), name: "Owner").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Sender").deviceID
        let connection: UUID
        if route == .subscription {
            let target = try await SubscriptionBudgetTests.authorize(service, device: owner)
            connection = try #require(target.connectionID)
        } else {
            let saved = try await service.saveCloudKey(.init(apiKey: "offline-inline-fixture", replace: false),
                                                        method: .openAIKey, deviceID: owner)
            connection = try #require(saved.cloudConnections?.first { $0.method == .openAIKey }?.id)
        }
        let enabled = try await service.enableCloudConnection(connection, deviceID: owner)
        let model = try #require(enabled.chatModels.first { $0.connectionID == connection })
        let target = try #require(ChatModelRoute(model, in: enabled))
        let chat = Chat(title: "Inline quotes", role: .task)
        try await service.store.update { state in
            state.app.chats = [chat]
            state.revise()
        }
        if scenario == .reviewInterrupted {
            _ = try await ReviewTestLibrary(root: root, store: service.store)
            let reviewer = try #require(await service.store.snapshot().app.models.first { $0.supportsLocalReview })
            try await service.store.update { $0.app.settings.reviewModelID = reviewer.id }
        }
        let state = await service.store.snapshot()
        var draft = ComparisonDraft(question: Self.conditions.joined(separator: "\n"),
                                    originals: Self.originals, mode: .inline)
        draft.choices = [.firstAndMain, .secondAndMain, .checksAndMain, .main, .withheld]
        if scenario.separateChecks { draft.separateChecks = true }
        let delivery = try #require(draft.delivery)
        try #require(delivery.version == (scenario.separateChecks ? 5 : 4))
        #expect(delivery.separateChecks == scenario.separateChecks)
        let text = delivery.question(for: .answer)
        try #require(Self.originals.allSatisfy { text.contains($0) })
        var consent = TurnSelection(revision: try #require(state.contextRevision))
        consent.modelID = model.id
        consent.preferenceRevision = state.app.settings.preferenceRevision
        consent.connectionID = target.connectionID
        consent.credentialRevision = target.credentialRevision
        consent.lookup = true
        consent.subagents = true
        consent.delivery = delivery
        let input = NewMessage(text: text, modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: consent, expectedRoute: target, requestID: UUID())
        let encoded = try AppJSON.encoder().encode(input)
        try #require(!String(decoding: encoded, as: UTF8.self).contains(Self.withheld))
        var raw = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var selection = try #require(raw["selection"] as? [String: Any])
        var packet = try #require(selection["delivery"] as? [String: Any])
        let omitted = packet.removeValue(forKey: "version")
        try #require(omitted != nil)
        selection["delivery"] = packet
        raw["selection"] = selection
        let missing = try JSONSerialization.data(withJSONObject: raw)
        #expect(throws: DecodingError.self) { _ = try AppJSON.decoder().decode(NewMessage.self, from: missing) }
        let decoded = try AppJSON.decoder().decode(NewMessage.self, from: encoded)
        _ = try await service.message(in: chat.id, input: decoded, deviceID: peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let accepted = await service.store.snapshot()
        let pin = try #require(accepted.context.requests[claim.run.id])
        try pin.validateFormat()
        try #require(pin.basisVersion == (scenario.separateChecks ? 9 : 8) && pin.permitsSubagents)
        #expect(pin.basis?.subagentVersion == 1)
        #expect(pin.selection?.delivery == delivery)
        #expect(pin.hasReviewedTeamInput)
        if scenario == .team || scenario == .separate {
            // Even matching the old basis number cannot turn this signed
            // delivery into its predecessor or switch its scheduling mode.
            for version in [2, 3, 4, 5] where version != delivery.version {
                packet["version"] = version
                let bytes = try JSONSerialization.data(withJSONObject: packet)
                var altered = pin
                altered.selection?.delivery = try AppJSON.decoder().decode(ComparisonDelivery.self, from: bytes)
                altered.basisVersion = (version == 3 || version == 5) ? 9 : 8
                #expect(throws: StorageError.self) { try altered.validateFormat() }
                var replaced = accepted
                replaced.context.requests[claim.run.id] = altered
                #expect(throws: (any Error).self) { try claim.validate(in: replaced, model: model) }
                if version < 4 {
                    #expect(!altered.hasReviewedTeamInput && !altered.permitsSubagents)
                    #expect(throws: (any Error).self) {
                        try replaced.reserveCall(UUID(), for: claim, purpose: .reply, modelID: model.id)
                    }
                    #expect(replaced.context.calls.isEmpty)
                }
            }
        }
        if scenario.separateChecks {
            // A stale or forged proposal cannot restore automatic planning
            // on the direct pair, even before either child has dispatched.
            var probe = accepted
            #expect(throws: (any Error).self) {
                try probe.reserveCall(UUID(), for: claim, purpose: .lookup, modelID: model.id)
            }
            #expect(probe.context.calls.isEmpty && probe.consumedLookups(for: claim.run.id) == 0)
            var changed = pin
            changed.basisVersion = 8
            #expect(throws: StorageError.self) { try changed.validateFormat() }
        }
        var unversioned = pin
        unversioned.basis?.subagentVersion = nil
        #expect(throws: StorageError.self) { try unversioned.validateFormat() }
        var downgraded = pin
        downgraded.basisVersion = 5
        #expect(throws: StorageError.self) { try downgraded.validateFormat() }

        if scenario == .openedPair {
            // The journal and first handoff have distinct durability points.
            let rows = (1...2).map {
                SubagentProgress(id: UUID(), ordinal: $0, local: false, source: .message, sourceOrdinal: $0)
            }
            try await service.store.updateSubagent(claim, event: .spawn(rows))
            let restarted = try await Self.open(host, route: route)
            let summary = try #require(try await restarted.taskProgress(claim.run.id, after: 0, deviceID: peer).summary)
            #expect(summary.status == .failed)
            #expect(await restarted.store.snapshot().context.calls.isEmpty)
            #expect(try await restarted.store.claimQueuedReply() == nil)
            await #expect(throws: (any Error).self) {
                try await restarted.resumeTask(claim.run.id, after: summary.sequence, deviceID: peer)
            }
            return
        }
        if [Scenario.beforeDispatch, .reviewInterrupted, .legacyWaitAfterPlan].contains(scenario) {
            let id = claim.run.id
            if scenario != .beforeDispatch {
                let call = UUID()
                try await service.store.update { state in
                    if scenario == .reviewInterrupted {
                        let reviewer = try #require(claim.reviewModelID)
                        try state.reserveCall(call, for: claim, purpose: .review, modelID: reviewer, reviewing: .lookup)
                    } else {
                        try state.reserveCall(call, for: claim, purpose: .lookup, modelID: model.id)
                    }
                    state.context.calls[call]?.dispatchedAt = .now
                    if scenario == .legacyWaitAfterPlan {
                        try state.stopReply(claim, status: .waiting, reason: ServerState.interruptedReplyReason)
                    }
                }
                if scenario == .legacyWaitAfterPlan {
                    let page = try await service.taskProgress(id, after: 0, deviceID: peer)
                    let wait = try #require(page.summary)
                    try #require(wait.status == .waiting)
                    await #expect(throws: (any Error).self) {
                        try await service.resumeTask(id, after: wait.sequence, deviceID: peer)
                    }
                }
            }
            let restarted = try await Self.open(host, route: route)
            let page = try await restarted.taskProgress(id, after: 0, deviceID: peer)
            let last = try #require(page.summary)
            #expect(try await restarted.store.claimQueuedReply() == nil)
            if scenario == .beforeDispatch {
                try #require(last.status == .waiting)
                _ = try await restarted.resumeTask(id, after: last.sequence, deviceID: peer)
                let retry = try #require(try await restarted.store.claimQueuedReply())
                #expect(retry.owner != claim.owner)
                #expect(await restarted.store.snapshot().context.calls.isEmpty)
            } else {
                #expect(last.status == .failed)
                let snapshot = await restarted.store.snapshot()
                #expect(snapshot.runs.first?.summary().error == RunSummary.reselectForNewMessage)
                #expect(snapshot.context.calls.count == 1)
                await #expect(throws: (any Error).self) {
                    try await restarted.resumeTask(id, after: last.sequence, deviceID: peer)
                }
                #expect(try await restarted.store.claimQueuedReply() == nil)
            }
            return
        }

        let receiver = Receiver(scenario, delivery: delivery) {
            _ = try await service.removeCloudConnection(connection, deviceID: owner)
        }
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: Self.transport(receiver, route: route))
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: host.directory), useLoop: true)
        if scenario == .separateInterrupted {
            try await Self.verifyInterruptedPair(runtime, receiver: receiver, service: service,
                                                 claim: claim, route: route, peer: peer)
            return
        }
        let status = await runtime.run()
        let order = await receiver.calls
        let end = await service.store.snapshot()
        let calls = Array(end.context.calls.values)
        #expect(calls.count == order.count)
        #expect(calls.allSatisfy { $0.taskID == claim.run.id && $0.attemptID == claim.owner.attemptID && $0.modelID == model.id })
        #expect(end.agentReceipts(claim.run.id).isEmpty)
        let complete = scenario != .invalidPlan && scenario != .revoke
        #expect((status == .completed) == complete)
        if scenario == .invalidPlan {
            #expect(status == .failed)
            #expect(end.runs.first?.summary().error == RunSummary.reselectForNewMessage)
        }
        if scenario == .revoke {
            #expect(end.app.cloudConnections?.contains { $0.id == connection } != true)
        }
        #expect(calls.filter { $0.purpose == .reply }.count == (complete ? 1 : 0))
        let progress = try await service.taskProgress(claim.run.id, after: 0, deviceID: peer)
        if scenario == .solo || !complete {
            #expect(order == (complete ? ["plan", "answer"] : ["plan"]))
            #expect(progress.events.allSatisfy { $0.subagents == nil })
        } else {
            if scenario.separateChecks {
                #expect(Set(order.prefix(2)) == ["I1", "I2"])
                let tail = Array(order.dropFirst(2))
                #expect(tail == ["coordinate", "answer"] || (scenario == .separate && tail == ["answer"]))
                #expect(calls.allSatisfy { $0.purpose != .lookup || $0.subagent != nil })
                #expect((end.context.requests[claim.run.id]?.lookupCount ?? 0) == 0)
                #expect(end.consumedLookups(for: claim.run.id) == 0)
                #expect(end.subagentCalls(claim.run.id) == order.count - 1)
            } else {
                #expect(order.count == 5 && order.first == "plan")
                #expect(Array(order.suffix(2)) == ["coordinate", "answer"])
            }
            #expect(progress.events.contains { $0.subagents?.map(\.stage) == [.running, .running] })
            let children = try #require(progress.summary?.subagents)
            #expect(children.compactMap(\.sourceOrdinal) == [1, 2])
            #expect(children.map(\.stage) == [.completed, scenario.secondFailure == nil ? .completed : .failed])
            #expect(children.last?.failure == scenario.secondFailure)
            if scenario == .separateFailure {
                let missing = calls.filter { $0.receivedAt == nil }
                #expect(missing.count == 1 && missing.first?.subagent?.id == children.last?.id)
            }
            #expect(Set(calls.compactMap { $0.subagent?.id }) == Set(children.map(\.id)))
            #expect(children.allSatisfy { !$0.local && $0.round == 1 })
        }
        let journal = String(decoding: try AppJSON.encoder().encode(progress.events), as: UTF8.self)
        #expect((Self.markers + Self.findings + [Self.withheld]).allSatisfy { !journal.contains($0) })
        let reopened = try await Self.open(host, route: route)
        #expect(try await reopened.store.claimQueuedReply() == nil)
        let restored = await reopened.store.snapshot()
        #expect(Set(restored.context.calls.keys) == Set(end.context.calls.keys))
        #expect(restored.runs.map(\.id) == [claim.run.id])
        // This checkout only adds the reader. Exercise a newer host's row
        // shape on an in-memory copy, never on the live or reopened store.
        if scenario == .solo {
            try Self.checkCapacityReader(restored, task: claim.run.id)
        }
        for snapshot in [end, restored] {
            let view = try #require(snapshot.chatState(for: peer).chats.first { $0.id == chat.id })
            #expect(view.messages.map(\.text) == (complete ? [text, Self.answer] : [text]))
            #expect(view.messages.allSatisfy { !$0.text.contains(Self.withheld) })
        }
    }

    private static func checkCapacityReader(_ original: ServerState, task: UUID) throws {
        let pin = try #require(original.context.requests[task])
        let answer = try #require(original.context.calls.first { $0.value.purpose == .reply })
        let id = answer.key
        #expect(original.context.calls.values.allSatisfy { $0.inlineCapacitySeal == nil })
        var onlyReply = original
        onlyReply.context.calls = [id:answer.value]
        #expect(throws: (any Error).self) { try onlyReply.validateSubagentCalls() }
        let stamp = try answer.value.capacitySeal(id:id,pin:pin)
        onlyReply.context.calls[id]?.inlineCapacitySeal = stamp
        // The original planner spent one lookup. A capacity-only answer
        // cannot inherit that count even with an otherwise valid seal.
        #expect(pin.lookupCount == 1)
        #expect(throws: (any Error).self) { try onlyReply.validateSubagentCalls() }
        onlyReply.context.requests[task]?.lookupCount = 0
        try onlyReply.validateSubagentCalls()
        var unsealed = onlyReply
        unsealed.context.calls[id]?.inlineCapacitySeal = nil
        #expect(throws: (any Error).self) { try unsealed.validateSubagentCalls() }
        var copy = try AppJSON.decoder().decode(ServerState.self,from:onlyReply.workspaceSnapshot())
        try copy.restoreRows(onlyReply.workspaceRows())
        try copy.validateSubagentCalls()
        #expect(copy.context.calls[id]?.inlineCapacitySeal == stamp)
        copy.context.calls[id]?.inlineCapacitySeal = "changed"
        #expect(throws: (any Error).self) { try copy.validateSubagentCalls() }
        var mixed = original
        mixed.context.calls[id]?.inlineCapacitySeal = stamp
        #expect(throws: (any Error).self) { try mixed.validateSubagentCalls() }
    }

    /// Simulate process shutdown only after both outgoing requests reached
    /// the transport. Join the previous worker before opening the same store.
    private static func verifyInterruptedPair(_ runtime: AgentRuntime, receiver: Receiver, service: AidesService,
                                              claim: ClaimedReply, route: SubagentFixture.Route, peer: UUID) async throws {
        let task = claim.run.id
        let before = try await withThrowingTaskGroup(of: WorkStatus.self) { group in
            group.addTask { await runtime.run() }
            try await receiver.bothPending()
            let snapshot = await service.store.snapshot()
            group.cancelAll()
            let outcome = try await group.next()
            try #require(outcome == .cancelled)
            return snapshot
        }
        let calls = before.context.calls
        try #require(calls.count == 2 && calls.values.allSatisfy {
            $0.taskID == task && $0.attemptID == claim.owner.attemptID && $0.subagent?.id != nil &&
                $0.purpose == .lookup && $0.dispatchedAt != nil && $0.receivedAt == nil
        })
        #expect(before.consumedLookups(for: task) == 0 && before.retryRequiresNewMessage(task))
        let reopened = try await open(service.host, route: route)
        let page = try await reopened.taskProgress(task, after: 0, deviceID: peer)
        let last = try #require(page.summary)
        try #require(last.status == .failed)
        let children = try #require(last.subagents)
        #expect(children.map(\.stage) == [.cancelled, .cancelled])
        #expect(children.allSatisfy { $0.sentToCloud == true })
        #expect(Set(children.map(\.id)) == Set(calls.values.compactMap { $0.subagent?.id }))
        #expect(try await reopened.store.claimQueuedReply() == nil)
        await #expect(throws: (any Error).self) {
            try await reopened.resumeTask(task, after: last.sequence, deviceID: peer)
        }
        #expect(try await reopened.store.claimQueuedReply() == nil)
        let restored = await reopened.store.snapshot()
        #expect(restored.runs.first?.summary().error == RunSummary.reselectForNewMessage)
        #expect(Set(restored.context.calls.keys) == Set(calls.keys))
        for (id, row) in calls {
            #expect(restored.context.calls[id]?.subagent == row.subagent)
            #expect(restored.context.calls[id]?.receivedAt == nil)
        }
        #expect(restored.context.requests[task]?.selection?.delivery?.version == 5)
        let chat = try #require(restored.chatState(for: peer).chats.first { $0.id == claim.chatID })
        #expect(chat.messages.map(\.role) == [.user])
        #expect(chat.messages.allSatisfy { !$0.text.contains(withheld) })
    }
}
#endif

#if DEBUG
extension ScopedInlineTests {
    private static let privateSupplements = [
        "Compare delivery dates.", "Do not show the following supplement to either reviewer.", "CedarDraft719."
    ]

    private static func checkWithheld(_ text: String) throws {
        for marker in ["Compare delivery dates", "following supplement", "CedarDraft719"] {
            try #require(!text.contains(marker))
        }
    }

    /// Intercept the actual MLX request after the dispatch fence. A receipt
    /// alone cannot tell us what data was given to the reviewer. Pair by
    /// full payload, not arrival order, since the children may overlap.
    private actor WithheldReviewProbe {
        let delivery: ComparisonDelivery
        let compact: Bool
        private var pending = Set<Data>()
        private(set) var sent = [String]()

        init(_ delivery: ComparisonDelivery, compact: Bool) {
            self.delivery = delivery
            self.compact = compact
        }

        func review(_ context: ModelContext) throws -> ModelOutput {
            try ScopedInlineTests.checkWithheld(try context.reviewableText())
            try #require(context.history.isEmpty && context.preference == nil && context.userUpdates.isEmpty)
            try #require(context.blocks.isEmpty && context.attachments.isEmpty && context.excerpts.isEmpty)
            try #require(context.currentMessage.role == .user)
            let parts = context.currentMessage.text.components(separatedBy: "\n\nData:\n")
            try #require(parts.count == 2 && parts[0].hasPrefix("Action: Send approved material for "))
            let inserted = pending.insert(Data(parts[1].utf8)).inserted
            try #require(inserted)
            return ModelOutput(text: #"{"allowed":true}"#, inputTokens: 13, outputTokens: 4)
        }

        func respond(_ frame: Frame) async throws -> String {
            try ScopedInlineTests.checkWithheld(frame.wire)
            // Decode the provider's posted instructions, user message and
            // all context blocks. Every byte must match an unused review.
            let payload = ModelContext(applicationInstructions: frame.rules,
                currentMessage: .init(role: .user, text: frame.current))
                .including(frame.blocks, localOnly: false, removalOrder: [])
            let reviewed = pending.remove(Data(try payload.reviewableText().utf8))
            try #require(reviewed != nil)
            let name: String
            let role: ComparisonDelivery.Role
            if frame.rules.contains("Inline comparison planner") {
                try #require(!delivery.separateChecks && frame.blocks.isEmpty)
                name = "plan"
                role = .planning
            } else if frame.rules.contains("Read-only subagent") {
                try #require(frame.blocks.isEmpty)
                let first = frame.rules.contains("original I1")
                try #require(first || frame.rules.contains("original I2"))
                name = first ? "I1" : "I2"
                role = first ? .first : .second
            } else if frame.rules.contains("Subagent coordinator") {
                let rows = try frame.rows("job")
                try #require(rows.allSatisfy { Set($0.keys) == ["id", "source", "status"] })
                name = "coordinate"
                role = .planning
            } else {
                try #require(frame.rules.contains("Inline comparison answer"))
                if compact {
                    try #require(frame.blocks.map(\.citation) == ["checks"])
                    #expect(frame.blocks[0].text == "I1 completed 13:24\nI2 completed 14:25")
                    #expect(frame.rules.contains("received 2 of 2 usable independent reports"))
                } else {
                    _ = try frame.rows("checks")
                }
                name = "answer"
                role = .answer
            }
            try #require(!sent.contains(name))
            sent.append(name)
            try #require(frame.current.utf8.elementsEqual(delivery.question(for: role).utf8))
            for (index, source) in ScopedInlineTests.originals.enumerated() {
                let included = role == .answer || name == "I\(index + 1)"
                try #require(frame.wire.contains(source) == included)
                try #require(frame.wire.contains(ScopedInlineTests.findings[index]) == (role == .answer && !compact))
            }
            switch name {
            case "plan": return ScopedInlineTests.proposal
            case "I1": return #"{"report":"AmberResult","quotes":["870 credits"]}"#
            case "I2":
                // Keep the second result pending so coordination gets its own review.
                let deadline = ContinuousClock.now + .seconds(6)
                while !sent.contains("coordinate") {
                    try Task.checkCancellation()
                    try #require(ContinuousClock.now < deadline)
                    try await Task.sleep(for: .milliseconds(5))
                }
                return #"{"report":"CopperResult","quotes":["910 credits"]}"#
            case "coordinate": return #"{"action":"wait"}"#
            default: return ScopedInlineTests.answer
            }
        }

        func verify() throws {
            try #require(pending.isEmpty)
            let expected: Set<String> = delivery.separateChecks
                ? ["I1", "I2", "coordinate", "answer"] : ["plan", "I1", "I2", "coordinate", "answer"]
            try #require(Set(sent) == expected && sent.last == "answer")
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [SubagentFixture.Route.subscription, .openai], [false, true])
    func withheldInlineReview(_ route: SubagentFixture.Route, _ separate: Bool) async throws {
        try await verifyReview(route, separate, compact: false)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func compactInlineReview(_ separate: Bool) async throws {
        try await verifyReview(.subscription, separate, compact: true)
    }

    private func verifyReview(_ route: SubagentFixture.Route, _ separate: Bool, compact: Bool) async throws {
        let window = compact ? 4096 : 65536
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: [
            "AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path
        ])
        let service = try await Self.open(host, route: route, window: window)
        let owner = try await service.pair(code: host.createInvite(), name: "Owner").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Sender").deviceID
        let connection: UUID
        if route == .subscription {
            let profile = try await SubscriptionBudgetTests.authorize(service, device: owner)
            connection = try #require(profile.connectionID)
        } else {
            let saved = try await service.saveCloudKey(.init(apiKey: "offline-inline-fixture", replace: false),
                                                        method: .openAIKey, deviceID: owner)
            connection = try #require(saved.cloudConnections?.first { $0.method == .openAIKey }?.id)
        }
        let enabled = try await service.enableCloudConnection(connection, deviceID: owner)
        let model = try #require(enabled.chatModels.first { $0.connectionID == connection })
        let target = try #require(ChatModelRoute(model, in: enabled))
        let chat = Chat(title: "Reviewed inline comparison", role: .task)
        let library = try await ReviewTestLibrary(root: root, store: service.store).library
        let reviewer = try #require(await service.store.snapshot().app.models.first { $0.supportsLocalReview })
        try await service.store.update { state in
            state.app.settings.reviewModelID = reviewer.id
            state.app.chats = [chat]
            state.revise()
        }
        let state = await service.store.snapshot()
        var originals = Self.originals
        if compact {
            // Use the same padding as the window fixture. Hundreds of
            // sentence boundaries would turn this into a parser stress test.
            originals[0] += String(repeating: " abc.", count: 22) + String(repeating: "x", count: 550)
        }
        var draft = ComparisonDraft(question: Self.privateSupplements.joined(separator: "\n"),
                                    originals: originals, mode: .inline)
        try #require(draft.delivery == nil)
        draft.withholdAll()
        draft.separateChecks = separate
        let delivery = try #require(draft.delivery)
        try #require(delivery.conditions.isEmpty && delivery.separateChecks == separate)
        let text = delivery.question(for: .answer)
        var consent = TurnSelection(revision: try #require(state.contextRevision))
        consent.modelID = model.id
        consent.preferenceRevision = state.app.settings.preferenceRevision
        consent.connectionID = target.connectionID
        consent.credentialRevision = target.credentialRevision
        consent.lookup = true
        consent.subagents = true
        consent.delivery = delivery
        let submission = NewMessage(text: text, modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: consent, expectedRoute: target, requestID: UUID())
        let encoded = try AppJSON.encoder().encode(submission)
        try Self.checkWithheld(String(decoding: encoded, as: UTF8.self))
        let decoded = try AppJSON.decoder().decode(NewMessage.self, from: encoded)
        _ = try await service.message(in: chat.id, input: decoded, deviceID: peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        try #require(claim.reviewModelID == reviewer.id)

        let probe = WithheldReviewProbe(delivery, compact: compact)
        let client = ModelClient(exchange: { request in
            try #require(route == .openai)
            let output = try await probe.respond(Frame(request, route: route))
            return try SubagentAPI.Reply.text(output).payload()
        }, exchangeLines: { request, receive in
            try #require(route == .subscription)
            let output = try await probe.respond(Frame(request, route: route))
            var bytes = 0
            for line in try HomeResearchReceiverTests.ProviderReply.text.events(answer: output) {
                try await receive(line)
                bytes += line.count
            }
            return bytes
        }, localGenerate: { request, _, _ in
            try #require(request.provider == .mlx)
            return try await probe.review(request.context)
        })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: host.directory), useLoop: true)
        let status = await runtime.run()
        try #require(status == .completed)
        try await probe.verify()
        let sent = await probe.sent
        let end = await service.store.snapshot()
        try end.validateSubagentCalls()
        let receipts = Array(end.context.calls.values)
        let reviews = receipts.filter { $0.purpose == .review }
        let provider = receipts.filter { $0.purpose != .review }
        try #require(reviews.count == sent.count && provider.count == sent.count)
        #expect(reviews.allSatisfy { $0.modelID == reviewer.id && $0.inputTokens == 13 && $0.outputTokens == 4 })
        #expect(receipts.allSatisfy { $0.taskID == claim.run.id && $0.receivedAt != nil })
        for call in provider {
            #expect(call.modelID == model.id)
            #expect(reviews.filter { $0.inlineReviewFor == call.purpose && $0.subagent == call.subagent }.count == 1)
        }
        let reopened = try await Self.open(host, route: route, window: window)
        #expect(try await reopened.store.claimQueuedReply() == nil)
        let restored = await reopened.store.snapshot()
        if compact { #expect(restored.context.requests[claim.run.id]?.contextLength == window) }
        #expect(Set(restored.context.calls.keys) == Set(end.context.calls.keys))
        for device in [owner, peer] {
            let view = try #require(restored.chatState(for: device).chats.first { $0.id == chat.id })
            #expect(view.messages.map(\.text) == [text, Self.answer])
            try Self.checkWithheld(String(decoding: try AppJSON.encoder().encode(view), as: UTF8.self))
            let page = try await reopened.taskProgress(claim.run.id, after: 0, deviceID: device)
            try Self.checkWithheld(String(decoding: try AppJSON.encoder().encode(page), as: UTF8.self))
        }
    }
}
#endif
