#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct CurrentChatDocumentTests {
    @Test func completePairsAreReadOnceInSourceOrderWithoutAnotherSubmission() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let source = "第 1 段 e\u{0301}\n\n    📚()\n    next()\nEnd"
        let first = try await chat.reply(source, answer: "First answer.")
        let after = await f.service.store.snapshot()
        let one = try after.currentChatDocument(chatID: f.chat.id, device: f.peer)
        #expect(one.entries.map(\.role) == [.user, .assistant])
        #expect(one.entries.map(\.text) == [source, "First answer."])
        #expect(one.entries.first?.text.utf8.elementsEqual(source.utf8) == true)
        var expected = [source, "First answer."]
        for index in 1...9 {
            let question = index > 7 ? "Same line" : "Question \(index)"
            let answer = index > 7 ? "Same answer" : "Response \(index) " + String(repeating: "在库。", count: 500)
            _ = try await chat.reply(question, peer: index.isMultiple(of: 2), answer: answer)
            expected += [question, answer]
        }
        let full = await f.service.store.snapshot()
        for device in [f.peer, f.owner] {
            let view = try full.currentChatDocument(chatID: f.chat.id, device: device)
            #expect(view.revision != one.revision)
            #expect(view.revision == (try full.currentChatDocument(chatID: f.chat.id, device: device)).revision)
            #expect(view.entries.map(\.text) == expected)
        }
        let other = try await AidesService(host: f.service.host)
        let reopened = await other.store.snapshot()
        #expect(try reopened.currentChatDocument(chatID: f.chat.id, device: f.peer).entries.map(\.text) == expected)
        let pending = try await chat.submit("This reply is still pending.")
        let during = await f.service.store.snapshot()
        let input = try ChatContextPreparation.prepare(work: pending.run, model: f.model, snapshot: during)
        #expect(!input.history.contains { $0.sourceMessageID == first.claim.origin })
        #expect(try during.currentChatDocument(chatID: f.chat.id, device: f.peer).entries.map(\.text) == expected)
        // Ordinary pre-document turns can still have authenticated request
        // and replay receipts, without the newer frame list.
        var older = full
        older.context.requests[first.claim.run.id]?.documentSequence = nil
        older.context.calls = older.context.calls.filter { $0.value.taskID != first.claim.run.id }
        #expect(try older.currentChatDocument(chatID: f.chat.id, device: f.peer).entries.map(\.text) == expected)
        var hidden = full
        try hidden.removeFixtureExchange(containing: first.claim.origin)
        let filtered = try hidden.currentChatDocument(chatID: f.chat.id, device: f.peer)
        #expect(filtered.entries.map(\.text) == Array(expected.dropFirst(2)))
        var switched = full
        let replacement = ModelProfile(name: "Other", kind: .mock, endpoint: "", model: "other")
        switched.app.models.append(replacement)
        switched.app.chats[0].modelID = replacement.id
        for id in [replacement.id, UUID(), nil] {
            switched.app.chats[0].modelID = id
            #expect(try switched.currentChatDocument(chatID: f.chat.id, device: f.peer).entries.map(\.text) == expected)
        }
        #expect(throws: (any Error).self) { try full.currentChatDocument(chatID: f.chat.id, device: UUID()) }
    }

    @Test func editsUseTheLiveRecipientButDoNotRedispatchTheirAuthor() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                        "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path],
                            deviceDescription: .init(family: .mini))
        let fields = Mutex(#","context_window":32768"#)
        let service = try await SubscriptionBudgetTests.subscriptionHost(host) { fields.withLock { $0 } }
        let owner = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Reader").deviceID
        let plan = try await SubscriptionBudgetTests.authorize(service, device: owner)
        _ = try await service.enableCloudConnection(try #require(plan.connectionID), deviceID: owner)
        let chat = try #require(try await service.createChat(
            .init(title: "Reader", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: owner).chats.first)

        func enqueue(_ text: String, in thread: UUID? = nil) async throws -> ClaimedReply {
            let app = await service.store.snapshot().app
            let model = try #require(app.models.first { $0.id == plan.id })
            let message = NewMessage(text: text, modelID: model.id, approveCloud: true,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: ChatModelRoute(model, in: app))
            _ = try await service.message(in: thread ?? chat.id, input: message, deviceID: owner)
            return try #require(try await service.store.claimQueuedReply())
        }
        func complete(_ claim: ClaimedReply, _ reply: String, edit: Bool = false) async throws {
            let count = Mutex(0)
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable }, exchangeLines: { request, send in
                let body = try #require(request.httpBody)
                let index = count.withLock { n in n += 1; return n }
                try #require(index <= 4)
                var result = reply
                let json = try ComponentJSONDocument.decode(body, path: "request")
                let rules = try #require(json["instructions"]?.stringValue)
                if Flagship.Frame.isLookup(rules) {
                    let token = try #require(rules.components(separatedBy: #""version":""#).last).prefix(12)
                    if edit && index == 1 {
                        result = #"{"context":{"version":"\#(token)","read":"t1","offset":0}}"#
                    } else if edit && index == 2 {
                        result = #"{"context":{"version":"\#(token)","compress":"t1","summary":"Dock 4"}}"#
                    } else { result = #"{"action":"answer"}"# }
                }
                let data = try HomeResearchReceiverTests.ProviderReply.text.events(answer: result)
                for event in data { try await send(event) }
                return data.reduce(0) { $0 + $1.count }
            })
            let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: client)
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: host.directory), useLoop: true)
            try #require(await runtime.run() == .completed)
        }
        let first = try await enqueue("Where is the meeting?")
        try await complete(first, "Dock 4 by the water.")
        // Ordinary discovery becomes available with another eligible chat.
        let second = try #require(try await service.createChat(
            .init(title: "Other", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: owner)
            .chats.first { $0.id != chat.id })
        let separate = try await enqueue("Separate subject.", in: second.id)
        try await complete(separate, "Separate answer.")
        let writer = try await enqueue("Organize our notes.")
        try await complete(writer, "Saved.", edit: true)
        let compact = await service.store.snapshot()
        try #require(compact.context.requests[writer.run.id]?.documentChanges?.first?.summary == "Dock 4")
        let folded = try compact.currentChatDocument(chatID: chat.id, device: peer)
        try #require(folded.entries.first?.role == nil && folded.entries.first?.text == "Dock 4")
        let control = try await enqueue("Which dock?")
        let snapshot = await service.store.snapshot()
        let current = try #require(snapshot.context.requests[control.run.id])
        let reviewer = ModelProfile(name: "Review fixture", kind: .mlx, endpoint: "",
                                    model: "test-only", downloadAvailable: true)
        var switched = snapshot
        switched.app.models.append(reviewer)
        switched.app.settings.reviewModelID = reviewer.id
        #expect(throws: (any Error).self) { try switched.validateRequest(writer.run, model: plan) }
        let history = try #require(switched.app.chats.first { $0.id == chat.id })
        let recipient = ChatHistory(switched, chat: history, before: try #require(history.messages.firstIndex { $0.id == control.origin }),
                                    work: control.run, local: false, viewingDevice: peer)
        let valid = WorkingDocument(current, state: switched, history: recipient, device: peer)
        #expect(valid.active[first.run.id]?.summary == "Dock 4")
        #expect(try switched.currentChatDocument(chatID: chat.id, device: peer).entries.first?.text == "Dock 4")

        // This control request completes before changing the catalog.
        try await complete(control, "Understood.")
        fields.withLock { $0 = #","context_window":65536"# }
        _ = try await service.chatGPT.refreshCatalog(deviceID: owner)
        let fresh = await service.store.snapshot()
        let next = try await enqueue("What is saved?")
        let updated = await service.store.snapshot()
        let reader = try #require(updated.context.requests[next.run.id])
        #expect(reader.basis?.target != current.basis?.target)
        #expect(reader.basis?.target.id == current.basis?.target.id)
        let doc = try updated.liveDocument(reader)
        #expect(doc.active[first.run.id]?.summary == "Dock 4" && doc.pairs.first?.reply.id == first.run.id)
        for device in [owner, peer] {
            let view = try fresh.currentChatDocument(chatID: chat.id, device: device)
            #expect(view.revision != folded.revision)
            #expect(view.entries.map(\.text) == ["Dock 4"] + doc.pairs.dropFirst().flatMap { [$0.user.text, $0.reply.text] })
            #expect(view.entries.first?.role == nil)
        }
    }
}
#endif
