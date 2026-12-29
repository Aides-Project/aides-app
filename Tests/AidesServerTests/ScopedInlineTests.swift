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

    enum Scenario: CaseIterable, Sendable {
        case team, solo, falseEvidence, invalidPlan, revoke
        case beforeDispatch, reviewInterrupted, legacyWaitAfterPlan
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

        func respond(_ frame: Frame) async throws -> String {
            if frame.rules.contains("Inline comparison planner") {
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
                // Hold the first callback until the other has completed and
                // the coordinator has actually received the progress update.
                if first {
                    try await wait(for: "coordinate")
                    return #"{"report":"AmberResult","quotes":["870 credits"]}"#
                }
                try await wait(for: "I1")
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
                let second = scenario == .falseEvidence ? "failed" : "completed"
                #expect(rows.compactMap { $0["status"] as? String } == ["running", second])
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
                    if scenario == .falseEvidence && index == 1 {
                        #expect(row["status"] as? String == "failed" && row["result"] == nil)
                        #expect(row["reason"] as? String == "unverified")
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

    private static func open(_ host: AidesServer.Host, route: SubagentFixture.Route) async throws -> AidesService {
        let blocked = ModelClient(exchange: { _ in throw SubagentAPI.Failure.unexpectedWire },
                                  exchangeLines: { _, _ in throw SubagentAPI.Failure.unexpectedWire })
        if route == .subscription {
            return try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: blocked) { #","context_window":65536"# }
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
        let delivery = try #require(draft.delivery)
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
        try #require(pin.basisVersion == 8 && pin.permitsSubagents)
        var unversioned = pin
        unversioned.basis?.subagentVersion = nil
        #expect(throws: StorageError.self) { try unversioned.validateFormat() }
        var downgraded = pin
        downgraded.basisVersion = 5
        #expect(throws: StorageError.self) { try downgraded.validateFormat() }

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
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: host.directory), useLoop: true).run()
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
            #expect(order.count == 5 && order.first == "plan")
            #expect(Array(order.suffix(2)) == ["coordinate", "answer"])
            #expect(progress.events.contains { $0.subagents?.map(\.stage) == [.running, .running] })
            let children = try #require(progress.summary?.subagents)
            #expect(children.compactMap(\.sourceOrdinal) == [1, 2])
            #expect(children.map(\.stage) == [.completed, scenario == .team ? .completed : .failed])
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
        for snapshot in [end, restored] {
            let view = try #require(snapshot.chatState(for: peer).chats.first { $0.id == chat.id })
            #expect(view.messages.map(\.text) == (complete ? [text, Self.answer] : [text]))
            #expect(view.messages.allSatisfy { !$0.text.contains(Self.withheld) })
        }
    }
}
#endif
