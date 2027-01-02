import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct TaskCostTests {
    @Test func onlyAnExactDirectAPIProfileCanUseThePriceSheet() {
        func target(_ provider: ProviderKind = .openAI, endpoint: String = CloudConnectionMethod.openAIKey.endpoint,
                    connection: UUID? = UUID()) -> TaskBasis.Model {
            TaskBasis.Model(ModelProfile(name: "Test", kind: provider, endpoint: endpoint,
                model: "gpt-6.3-astra", connectionID: connection))
        }
        #expect(target().acceptsAstraRate(method: .openAIKey))
        #expect(!target(.chatGPT).acceptsAstraRate(method: .chatGPTSubscription))
        #expect(!target(.mlx).acceptsAstraRate(method: .openAIKey))
        #expect(!target().acceptsAstraRate(method: nil))
        #expect(!target(connection: nil).acceptsAstraRate(method: .openAIKey))
        #expect(!target(endpoint: "https://forwarder.example/v1").acceptsAstraRate(method: .openAIKey))
    }

    enum Price: CaseIterable, Sendable { case reported, estimated, wrongTarget, autoTier }

    @Test(arguments: Price.allCases)
    func receiptSettlesOnceAndReachesOnlyTheNextFrame(_ price: Price) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = price == .wrongTarget ? "gpt-test" : "gpt-6.3-astra"
        let (service, claim, _, registry, input) = try await LedgerContinuationTests().cloudFixture(directory, modelName: name)
        let frames = Mutex<[String]>([])
        let client = ModelClient(exchange: { request in
            let body = try #require(request.httpBody)
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let instructions = try #require(object["instructions"] as? String)
            let first = frames.withLock { $0.append(instructions); return $0.count == 1 }
            let text = first ? #"{"action":"answer"}"# : "Done."
            var usage: [String: Any] = [
                "input_tokens": 100, "output_tokens": 10,
                "input_tokens_details": [
                    "cached_tokens": 31, "cache_write_tokens": 7,
                    "cache_write_tokens_details": ["ttl_30m_tokens": 2, "ttl_12h_tokens": 5]
                ],
                "irrelevant": "IGNORE-ME"
            ]
            if price == .reported {
                usage["cost"] = ["amount": first ? 0.005 : 0.07, "currency": "USD"] as [String: Any]
            }
            let json: [String: Any] = [
                "status": "completed", "model": "gpt-6.3-astra",
                "service_tier": price == .autoTier ? "auto" : "default", "usage": usage,
                "output": [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]]
            ]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: json))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, useLoop: true).run()
        let received = frames.withLock { $0 }
        try #require(status == .completed && received.count == 2)
        #expect(received[0].contains("API cost unknown, cache unknown"))
        let first: String, total: String
        switch price {
        case .reported:
            first = "USD 0.005 (provider reported)"
            total = "USD 0.075 (provider reported)"
        case .estimated:
            first = "USD 0.0010284 (OpenAI Standard token estimate)"
            total = "USD 0.0020568 (OpenAI Standard token estimate)"
        case .wrongTarget, .autoTier:
            first = "unknown"
            total = "unknown"
        }
        #expect(received[1].contains("API cost \(first), cache read 31 / write 7"))
        #expect(!received[1].contains("IGNORE-ME"))
        let stored = try #require(try StateStore<ServerState>.readExisting(directory: directory))
        let task = claim.run.id
        #expect(stored.taskCost(for: task) == "cost \(total), cache read 62 / write 14")
        #expect(stored.taskCost(for: UUID()) == nil)
        #expect(stored.app.metrics.requests == 2 && stored.app.metrics.inputTokens == 200)
        #expect(stored.app.chats.first?.messages.map(\.text) == [input.text, "Done."])
        let data = try AppJSON.encoder().encode(Array(stored.context.calls.values))
        #expect(!String(decoding: data, as: UTF8.self).contains("IGNORE-ME"))
    }

    @Test func partialAndMixedCurrencyReceiptsNeverClaimACompleteTotal() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, claim, model, _, _) = try await LedgerContinuationTests().cloudFixture(directory)
        let task = claim.run.id, a = UUID(), b = UUID(), unsent = UUID()
        var state = await service.store.snapshot()
        for id in [a, b, unsent] {
            try state.reserveCall(id, for: claim, purpose: .lookup, modelID: model.id)
            if id != unsent { state.context.calls[id]?.dispatchedAt = .now }
        }
        func result(_ id: UUID, _ currency: String) -> CallResult {
            var value = ModelOutput(text: "ignored", inputTokens: 32, outputTokens: 6)
            value.providerUsage = ProviderUsageDetails(responses: .object([
                "input_tokens": .number(32), "input_tokens_details": .object(["cached_tokens": .number(13)]),
                "cost": .number(0.5), "currency": .string(currency)
            ]))
            return .init(id: id, output: value)
        }
        #expect(state.taskCost(for: task) == nil)
        let notSent = state.receive(result(unsent, "USD"), for: claim.owner)
        let late = state.receive(result(b, "USD"), for: claim.owner)
        let duplicate = state.receive(result(b, "USD"), for: claim.owner)
        #expect(!notSent && late && !duplicate)
        #expect(state.taskCost(for: task) ==
            "cost unknown, subtotal USD 0.5 (provider reported) 1/2 calls, cache read 13 (1/2 calls) / write unknown")
        let second = state.receive(result(a, "EUR"), for: claim.owner)
        #expect(second && state.app.metrics.requests == 2)
        #expect(state.taskCost(for: task) == "cost unknown, cache read 26 / write unknown")
    }
}
