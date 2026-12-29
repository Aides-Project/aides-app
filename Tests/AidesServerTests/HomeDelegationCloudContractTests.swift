import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// A manual transition from Home to ordinary chat. Authentication, catalog
/// and both Responses transports stay inside this isolated test.
struct HomeDelegationCloudContractTests {
    @Test(arguments: [false, true])
    func onlyTheReviewedQuestionCanReachTheApprovedSubscription(_ rotated: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let prior = try await ContinuityConversation(fixture: f).reply("Private tide note QS83.", answer: "Draft KW31.")
        let service = try await SubscriptionBudgetTests.subscriptionHost(f.service.host) { "" }
        let model = try await SubscriptionBudgetTests.authorize(service, device: f.owner)
        let connection = try #require(model.connectionID)
        let enabled = try await service.enableCloudConnection(connection, deviceID: f.owner)
        let route = try #require(ChatModelRoute(model, in: enabled))
        let home = try await service.homeSnapshot(f.owner)
        var ask = HomeAgentAction(workspaceID: home.workspaceID, action: .ask)
        ask.conversationID = UUID()
        ask.language = "en"
        ask.question = "Help me draft a research question. Keep project HX52 private."
        let local = try await service.homeAction(ask, device: f.owner)
        #expect(!local.modelAvailable && local.conversations.first?.turns.count == 1)

        let before = await service.store.snapshot()
        var scope = TurnSelection(revision: try #require(before.contextRevision))
        scope.messageOnly = true
        scope.modelID = route.modelID
        scope.connectionID = route.connectionID
        scope.credentialRevision = route.credentialRevision
        scope.preferenceRevision = before.app.settings.preferenceRevision
        let id = UUID()
        let question = "Compare IJ63 tides at 3 m and 1 m. Use only these readings."
        func request(approved: Bool) -> NewMessage {
            NewMessage(text: question, modelID: route.modelID, approveCloud: approved,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: scope,
                expectedRoute: route, requestID: id)
        }
        await #expect(throws: (any Error).self) {
            try await service.message(in: f.chat.id, input: request(approved: false), deviceID: f.owner)
        }
        let denied = await service.store.snapshot()
        #expect(denied.runs.map(\.id) == [prior.claim.run.id])
        #expect(denied.context.calls.values.allSatisfy { $0.taskID == prior.claim.run.id })
        #expect(try await service.store.claimQueuedReply() == nil)

        // The reviewed text is submitted by the user on the chat route.
        let reviewed = request(approved: true)
        let first = try await service.message(in: f.chat.id, input: reviewed, deviceID: f.owner)
        let retry = try await service.message(in: f.chat.id, input: reviewed, deviceID: f.owner)
        #expect(first.revision == retry.revision)
        if rotated {
            _ = try await SubscriptionBudgetTests.authorize(service, device: f.owner, replace: true)
            _ = try await service.enableCloudConnection(connection, deviceID: f.owner)
        }
        let claim = try #require(try await service.store.claimQueuedReply())
        #expect(claim.run.submissionID == id && claim.run.approvedCloud)
        let bodies = Mutex<[String]>([])
        @Sendable func respond(_ input: URLRequest) throws -> String {
            let data = try #require(input.httpBody)
            bodies.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
            return #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Synthetic report BT45."}]}]}"#
        }
        let client = ModelClient(exchange: { input in
            HTTPPayload(statusCode: 200, body: Data(try respond(input).utf8))
        }, exchangeLines: { input, receive in
            let body = try respond(input)
            let data = Data(#"data: {"type":"response.completed","response":\#(body)}"#.utf8)
            try await receive(data)
            return data.count
        })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let result = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: service.host.directory), useLoop: true).run()
        #expect(result == (rotated ? .waiting : .completed))
        let sent = bodies.withLock { $0 }
        #expect(sent.count == (rotated ? 0 : 1))
        if !rotated {
            let wire = try #require(sent.first)
            #expect(wire.contains(question))
            #expect(!wire.contains("HX52") && !wire.contains("QS83") && !wire.contains("KW31"))
        }
        let reopened = try await SubscriptionBudgetTests.subscriptionHost(f.service.host) { "" }
        let recovered = try await reopened.message(in: f.chat.id, input: reviewed, deviceID: f.owner)
        let task = claim.run.id
        let summary = try #require(recovered.tasks.first { $0.id == task })
        #expect(summary.status == result && summary.modelID == route.modelID)
        let end = await reopened.store.snapshot()
        #expect(end.runs.filter { $0.submissionID == id }.map(\.id) == [task])
        let calls = end.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
        #expect(calls.count == sent.count)
        let chat = try #require(end.app.chats.first { $0.id == f.chat.id })
        #expect(chat.messages.first { $0.id == task }?.text == (rotated ? nil : "Synthetic report BT45."))
        #expect(try await reopened.store.claimQueuedReply() == nil)
    }
}
