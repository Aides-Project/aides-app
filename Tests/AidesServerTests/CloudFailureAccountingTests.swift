#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Only the HTTP exchanges are simulated. Verify the actual dispatch,
/// persistence and duplicate-delivery boundaries on a failed final answer.
struct CloudFailureAccountingTests {
    @Test(arguments: [CloudConnectionMethod.anthropicKey, .xAIKey], [true, false])
    func truncatedAnswerKeepsOnlyProvenUsage(_ method: CloudConnectionMethod, _ withUsage: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let connection = CloudConnection(method: method, isEnabled: true, modelCount: 1, credentialRevision: 1)
        let model = ModelProfile(name: "Synthetic", kind: method.kind, endpoint: method.endpoint,
            model: method == .anthropicKey ? "claude-sonnet-4-6" : "grok-4",
            hasCredential: true, connectionID: connection.id)
        try await service.store.update { state in
            state.app.models.append(model)
            state.app.cloudConnections = [connection]
            state.revise()
        }
        let key = try await service.store.snapshot().keyFiles(for: connection).id(for: model)
        try service.host.saveAPIKey("test-key", for: key)
        _ = try await service.selectChatModel(model.id, in: f.chat.id, deviceID: f.peer)
        let state = await service.store.snapshot()
        let route = try #require(ChatModelRoute(model, in: state.app))
        var selection = TurnSelection(revision: try #require(state.contextRevision))
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.preferenceRevision = state.app.settings.preferenceRevision
        selection.approved = []
        selection.lookup = false
        selection.messageOnly = true
        let input = NewMessage(text: "Give a brief greeting.", modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let client = ModelClient(exchange: { _ in
            try #require(method == .anthropicKey)
            let usage = withUsage ? #"{"input_tokens":115,"cache_read_input_tokens":7,"output_tokens":4}"# : "null"
            let body = #"{"role":"assistant","stop_reason":"max_tokens","content":[{"type":"text","text":"partial"}],"usage":\#(usage)}"#
            return HTTPPayload(statusCode: 200, body: Data(body.utf8))
        }, exchangeLines: { _, receive in
            try #require(method == .xAIKey)
            let last = #"data: {"choices":[{"delta":{},"finish_reason":"length"}]}"#
            let counts = #"data: {"choices":[],"usage":{"prompt_tokens":122,"completion_tokens":4,"prompt_tokens_details":{"cached_tokens":7}}}"#
            let lines = withUsage ? [last, counts, "data: [DONE]"] : [last, "data: [DONE]"]
            for line in lines { try await receive(Data(line.utf8)) }
            return lines.reduce(0) { $0 + $1.utf8.count }
        })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
            localModels: service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: service.host.directory), useLoop: true)
        let status = await runtime.run()
        #expect(status == .failed)
        let reopened = try await AidesService(host: service.host)
        var end = await reopened.store.snapshot()
        let rows = end.context.calls.filter { $0.value.taskID == claim.run.id }
        try #require(rows.count == 1)
        let (callID, row) = try #require(rows.first)
        #expect(row.dispatchedAt != nil && row.purpose == .reply && row.modelID == model.id)
        #expect(end.app.chats.first?.messages.map(\.role) == [.user])
        #expect(end.app.metrics.requests == (withUsage ? 1 : 0))
        if withUsage {
            #expect(row.receivedAt != nil && row.inputTokens == 122 && row.outputTokens == 4)
            #expect(row.providerUsage?.cacheRead == 7)
            let duplicate = end.receiveUsage(callID, for: claim.owner, inputTokens: 122, outputTokens: 4, networkBytes: 12)
            #expect(!duplicate && end.app.metrics.requests == 1 && end.app.metrics.inputTokens == 122)
        } else {
            #expect(row.receivedAt == nil && row.inputTokens == nil && row.outputTokens == nil)
        }
    }
}
#endif
