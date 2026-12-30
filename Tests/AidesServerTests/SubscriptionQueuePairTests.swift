#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import Vapor

/// The subscription transport is a deterministic local receiver. It checks the
/// actual request, not a guessed answer or a model's account of what it saw.
struct SubscriptionQueuePairTests {
    private enum FixtureError: Error { case unexpectedWire }
    private struct Observation: Sendable {
        let hasParent, hasReply, hasBothValues, hasNewText, emptyHistory: Bool
    }

    @Test(arguments: [false, true], [
        "Compare the original and revised widths for this drawing. State both values and the difference.",
        "Compare the two widths for this drawing. State both values and the difference."
    ])
    func originalEvidenceThenExplicitResupply(_ excludeParent: Bool, _ question: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path])
        let service = try await SubscriptionBudgetTests.subscriptionHost(host) { #","context_window":32768"# }
        let owner = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let model = try await SubscriptionBudgetTests.authorize(service, device: owner)
        let connection = try #require(model.connectionID)
        let app = try await service.enableCloudConnection(connection, deviceID: owner)
        let route = try #require(ChatModelRoute(model, in: app))
        let made = try await service.createChat(.init(title: "Diagram", role: .task, projectID: nil,
                                                    areaID: nil, id: nil), deviceID: owner)
        let chat = try #require(made.chats.first?.id)
        let store = service.store
        let measurements = "Original width 248 mm. Revised width 261 mm."
        let report = "Review drawing Fjord73. " + measurements
        let receipt = "Draft Fern64 records the revised width."
        let missing = "Please provide the original and revised measurements to compare."
        let comparison = "The width changed from 248 mm to 261 mm, an increase of 13 mm."
        let supplied = question + "\nReplacement Birch92. " + measurements
        let file = ChatFileAttachment(name: "recheck.txt", text: measurements)
        let observed = Mutex<[Observation]>([])
        let client = ModelClient(exchange: { _ in throw FixtureError.unexpectedWire }, exchangeLines: { request, receive in
            guard let data = request.httpBody,
                  let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let input = body["input"] as? [[String: Any]],
                  let rules = body["instructions"] as? String,
                  let final = input.last, final["role"] as? String == "user" else { throw FixtureError.unexpectedWire }
            let text = String(decoding: data, as: UTF8.self)
            let prior = input.dropLast()
            let current = String(decoding: try JSONSerialization.data(withJSONObject: final),
                                 as: UTF8.self)
            let facts = Observation(
                hasParent: prior.contains { $0["role"] as? String == "user" && $0["content"] as? String == report },
                hasReply: prior.contains { $0["role"] as? String == "assistant" && $0["content"] as? String == receipt },
                hasBothValues: text.contains(measurements),
                hasNewText: current.contains("Birch92") && current.contains(measurements),
                emptyHistory: prior.isEmpty)
            // A local omission must not disclose the presence of a withheld
            // exchange or its identifiers in the provider instructions.
            guard !rules.contains("The preceding exchange is unavailable."),
                  !rules.contains("The previous exchange was withheld."),
                  !rules.contains("Fjord73"), !rules.contains("Fern64") else { throw FixtureError.unexpectedWire }
            let step = observed.withLock { $0.append(facts); return $0.count }
            let answer: String
            switch step {
            case 1:
                guard current.contains(report), prior.isEmpty else { throw FixtureError.unexpectedWire }
                answer = receipt
            case 2:
                guard current.contains(question), !facts.hasNewText, !current.contains(measurements) else {
                    throw FixtureError.unexpectedWire
                }
                if facts.hasParent, facts.hasReply, facts.hasBothValues {
                    answer = comparison
                } else {
                    guard !text.contains("Fjord73"), !text.contains("Fern64"),
                          !text.contains("248 mm"), !text.contains("261 mm") else { throw FixtureError.unexpectedWire }
                    answer = missing
                }
            case 3:
                guard current.contains(question), prior.isEmpty, facts.hasNewText else { throw FixtureError.unexpectedWire }
                guard !text.contains("Fjord73"), !text.contains("Fern64") else { throw FixtureError.unexpectedWire }
                answer = comparison
            default: throw FixtureError.unexpectedWire
            }
            let payload: [String: Any] = ["type": "response.completed", "response": ["status": "completed",
                "output": [["type": "message", "role": "assistant",
                            "content": [["type": "output_text", "text": answer]]]]]]
            let event = Data("data: ".utf8) + (try JSONSerialization.data(withJSONObject: payload))
            try await receive(event)
            return event.count
        })
        let gateway = ModelGateway(host: host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        func send(_ text: String, _ attachment: ChatFileAttachment?, approved: Bool = true,
                  selection: TurnSelection? = nil) async throws {
            let input = NewMessage(text: text, modelID: model.id, approveCloud: approved, cloudPreferenceRevision: nil,
                computerObservation: nil, attachments: attachment.map { [$0] }, toolkitResourceID: nil,
                toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
            _ = try await service.message(in: chat, input: input, deviceID: owner)
        }
        func queue(_ claim: ClaimedReply) async throws -> AppState {
            let state = await store.snapshot()
            let run = try #require(state.chatState(for: peer).tasks.first { $0.id == claim.run.id })
            let add = ChatFollowUpRequest(workspaceID: try #require(state.workspaceID), chatID: chat, taskID: run.id,
                originMessageID: claim.origin, attemptID: run.followUpAttemptID, requestID: UUID(), mode: .queue,
                text: question, expectedRoute: route, approveCloud: true,
                cloudPreferenceRevision: state.app.settings.preferenceRevision)
            return try await service.followUp(in: chat, input: add, deviceID: peer)
        }
        func run(_ claim: ClaimedReply, expecting expected: String) async throws {
            let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: host.directory), useLoop: true).run()
            try #require(status == .completed)
            let state = await store.snapshot()
            let calls = state.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
            #expect(calls.count == 1 && calls.first?.purpose == .reply)
            for device in [peer, owner] {
                let conversation = try #require(state.chatState(for: device).chats.first { $0.id == chat })
                #expect(conversation.messages.first { $0.id == claim.run.id }?.text == expected)
            }
        }
        try await send(report, nil)
        let parent = try #require(try await store.claimQueuedReply())
        let offered = try await queue(parent)
        let queued = try #require(offered.chatFollowUps.first { $0.taskID == parent.run.id }?.queuedTaskID)
        try await run(parent, expecting: receipt)
        if excludeParent {
            try await store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .exclude(parent.origin, true)), device: owner)
            }
        }
        let child = try #require(try await store.claimQueuedReply())
        try #require(child.run.id == queued)
        let snapshot = await store.snapshot()
        let pin = try #require(snapshot.context.requests[queued])
        #expect(pin.queuedAfter == parent.run.id && pin.queueHistoryRevision != nil)
        #expect(pin.selection == nil && pin.basis?.attachmentDigest == nil)
        let room = try #require(snapshot.app.chats.first { $0.id == chat })
        let index = try #require(room.messages.firstIndex { $0.id == child.origin })
        let history = ChatHistory(snapshot, chat: room, before: index, work: child.run, local: false)
        #expect(history.previousUnavailable == excludeParent)
        try await run(child, expecting: excludeParent ? missing : comparison)
        let trace = try #require(await store.snapshot().context.traces[queued])
        #expect(trace.omissions.contains { $0.hasPrefix("The previous exchange was withheld.") } == excludeParent)
        #expect(trace.sources.isEmpty)

        // This route cannot upload local files. The user supplies the values
        // again as new text, explicitly limited to the current message.
        do {
            try await send(question, file)
            Issue.record("Local attachment entered a subscription request")
        } catch let error as AbortError { #expect(error.status == .badRequest) }
        let after = await store.snapshot()
        var scope = TurnSelection(revision: try #require(after.contextRevision))
        scope.messageOnly = true
        scope.modelID = route.modelID
        scope.connectionID = route.connectionID
        scope.credentialRevision = route.credentialRevision
        scope.preferenceRevision = after.app.settings.preferenceRevision
        let selected = scope
        await #expect(throws: (any Error).self) { try await send(supplied, nil, approved: false, selection: selected) }
        #expect(observed.withLock { $0.count } == 2)
        try await send(supplied, nil, selection: selected)
        let next = try #require(try await store.claimQueuedReply())
        let newPin = try #require(await store.snapshot().context.requests[next.run.id])
        #expect(newPin.selection?.messageOnly == true && newPin.queuedAfter == nil)
        do {
            _ = try await queue(next)
            Issue.record("Unexpected queue on a message-only cloud turn")
        } catch let error as AbortError { #expect(error.status == .badRequest) }
        try await run(next, expecting: comparison)
        let records = observed.withLock { $0 }
        try #require(records.count == 3)
        #expect(records[1].hasParent == !excludeParent && records[1].hasReply == !excludeParent)
        #expect(records[1].hasBothValues == !excludeParent)
        #expect(records[1].emptyHistory == excludeParent)
        #expect(records[2].hasNewText)
        let final = await store.snapshot()
        #expect(final.runs.count == 3 && final.chatState(for: peer).chatFollowUps.count == 1)
        if excludeParent { #expect(final.contextVisibility?[parent.origin] == 0) }
    }
}
#endif
