import AidesCore
@testable import AidesExecution
import Foundation
import Testing

struct ProviderRejectedUsageTests {
    private actor Ledger {
        private(set) var receipts = [ModelOutput]()
        func record(_ receipt: ModelOutput) { receipts.append(receipt) }
    }

    enum Route: CaseIterable, Sendable { case api, subscription, native }

    private static let counts = #""usage":{"input_tokens":117,"output_tokens":31,"input_tokens_details":{"cached_tokens":27},"cost":{"amount":0.125,"currency":"USD"}}"#
    private static let message = #"{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Not a command"}]}"#

    private func request(_ route: Route, _ ledger: Ledger) -> ModelRequest {
        var context = ModelContext(applicationInstructions: "Decide.",
                                   currentMessage: .init(role: .user, text: "Check a synthetic item."))
        if route == .native {
            context.responseFunctions = .init(tools: [.object(["name": .string("open_url")])],
                                              replay: [:], multipleCalls: true)
        }
        var input = ModelRequest(provider: route == .subscription ? .chatGPT : .openAI,
            endpoint: URL(string: "https://api.openai.com/v1")!, model: "fixture", apiKey: "fixture",
            context: context, requiresCompleteOutput: true)
        input.requiresSingleDecision = route != .native
        input.rejectsProviderRefusal = true
        input.recordRejectedUsage = { receipt in await ledger.record(receipt) }
        return input
    }

    private func provider(_ body: String, event: String = "response.completed",
                          prefix: [String] = []) -> ModelClient {
        ModelClient(exchange: { _ in HTTPPayload(statusCode: 200, body: Data(body.utf8)) },
                    exchangeLines: { _, receive in
            let lines = prefix + [#"data: {"type":"\#(event)","response":\#(body)}"#, "data: [DONE]"]
            for line in lines { try await receive(Data(line.utf8)) }
            return lines.reduce(0) { $0 + $1.utf8.count }
        })
    }

    private func verify(_ ledger: Ledger) async throws {
        let receipts = await ledger.receipts
        try #require(receipts.count == 1)
        let receipt = receipts[0]
        #expect(receipt.text.isEmpty && receipt.functionCalls.isEmpty)
        #expect(receipt.inputTokens == 117 && receipt.outputTokens == 31)
        #expect(receipt.providerUsage?.cacheRead == 27)
        #expect(receipt.providerUsage?.charge?.currency == "USD")
        #expect(receipt.providerUsage?.charge?.amount == Decimal(125) / 1000)
        #expect(receipt.networkBytes > 0)
    }

    @Test(arguments: Route.allCases)
    func incompleteAndAmbiguousOutputsAreBilledWithoutAdoptingThem(_ route: Route) async throws {
        let incomplete = #"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[\#(Self.message)],\#(Self.counts)}"#
        let split = #"{"status":"completed","output":[\#(Self.message),\#(Self.message)],\#(Self.counts)}"#
        for (body, event, error) in [(incomplete, "response.incomplete", ModelExecutionError.outputLimit),
                                     (split, "response.completed", route == .native ? .unexpectedResponse : .rejected)] {
            let ledger = Ledger()
            await #expect(throws: error) {
                try await provider(body, event: event).generateStreaming(request(route, ledger)) { _ in
                    Issue.record("No text may be adopted from a rejected decision.")
                }
            }
            try await verify(ledger)
        }
    }

    @Test func earlyRefusalSealsTheStreamButTerminalUsageStillCounts() async throws {
        let ledger = Ledger()
        let body = #"{"status":"completed","output":[\#(Self.message)],\#(Self.counts)}"#
        let client = provider(body, prefix: [
            #"data: {"type":"response.refusal.delta","delta":"Declined."}"#,
            #"data: {"type":"response.output_text.delta","delta":"Not a command"}"#
        ])
        await #expect(throws: ModelExecutionError.rejected) {
            try await client.generateStreaming(request(.subscription, ledger)) { _ in
                Issue.record("A later delta cannot revive the response.")
            }
        }
        try await verify(ledger)
    }

    @Test(arguments: Route.allCases)
    func cancellationAtTerminalDeliveryKeepsOnlyTheReceipt(_ route: Route) async throws {
        let ledger = Ledger()
        let body = #"{"status":"completed","output":[\#(Self.message)],\#(Self.counts)}"#
        let client = ModelClient(exchange: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return HTTPPayload(statusCode: 200, body: Data(body.utf8))
        }, exchangeLines: { _, receive in
            let frame = Data(#"data: {"type":"response.completed","response":\#(body)}"#.utf8)
            withUnsafeCurrentTask { $0?.cancel() }
            try await receive(frame)
            return frame.count
        })
        let frame = request(route, ledger)
        let call = Task { try await client.generate(frame) }
        await #expect(throws: CancellationError.self) { try await call.value }
        try await verify(ledger)
    }

    @Test func contradictoryTerminalEventsCannotSupplyAChargeOrAnAnswer() async throws {
        let first = #"data: {"type":"response.completed","response":{"status":"completed","output":[\#(Self.message)],\#(Self.counts)}}"#
        let next = #"{"status":"completed","output":[\#(Self.message)],"usage":{"input_tokens":70,"output_tokens":17}}"#
        let ledger = Ledger()
        await #expect(throws: ModelExecutionError.unexpectedResponse) {
            try await provider(next, prefix: [first]).generate(request(.subscription, ledger))
        }
        #expect(await ledger.receipts.isEmpty)
    }

    @Test(arguments: [Route.api, .native])
    func explicitCommentaryCannotBecomeAnAnswerOrACommand(_ route: Route) async throws {
        let progress = #"{"type":"message","role":"assistant","status":"completed","phase":"commentary","content":[{"type":"output_text","text":"{\"action\":\"terminal_start\",\"command\":\"not-an-action\"}"}]}"#
        let final = #"{"type":"message","role":"assistant","status":"completed","phase":"final_answer","content":[{"type":"output_text","text":"Finished."}]}"#
        let call = #"{"type":"function_call","call_id":"new1","name":"open_url","status":"completed","arguments":"{}"}"#
        func source(_ items: String) -> ModelClient {
            provider(#"{"status":"completed","output":[\#(items)],\#(Self.counts)}"#)
        }
        let ledger = Ledger()
        let answer = try await source(progress + "," + final).generate(request(route, ledger))
        #expect(answer.text == "Finished." && answer.functionCalls.isEmpty)
        if route == .native {
            let action = try await source(progress + "," + call).generate(request(route, ledger))
            #expect(action.text.isEmpty && action.functionCall?.id == "new1")
            #expect(action.functionCall?.arguments == "{}")
        }
        #expect(await ledger.receipts.isEmpty)
        let refused = progress.replacing(#""type":"output_text""#, with: #""type":"refusal""#)
        let partial = progress.replacing("completed", with: "incomplete")
        let last = route == .native ? call : final
        for items in [progress, progress + "," + Self.message, refused + "," + last, partial + "," + last,
                      progress + "," + final + "," + call, progress + "," + call + "," + final] {
            let rejected = Ledger()
            await #expect(throws: ModelExecutionError.self) {
                try await source(items).generate(request(route, rejected))
            }
            try await verify(rejected)
        }
    }

    @Test(arguments: Route.allCases)
    func exactRateMetadataIsRequiredForAnAPIEstimate(_ route: Route) async throws {
        let counts = #""model":"gpt-6.3-astra","service_tier":"default","usage":{"input_tokens":120,"output_tokens":30,"input_tokens_details":{"cached_tokens":20,"cache_write_tokens":0}}"#
        let input = request(route, Ledger())
        let valid = #"{"status":"completed","output":[\#(Self.message)],\#(counts)}"#
        let result = try await provider(valid).generate(input)
        let charge = result.providerUsage?.charge
        #expect(result.providerUsage?.cacheRead == 20)
        if route == .subscription {
            #expect(charge == nil)
        } else {
            #expect(charge?.estimated == true && charge?.currency == "USD")
            #expect(charge?.amount == Decimal(20_080) / 10_000_000)
        }
        let incomplete = #"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},\#(counts)}"#
        let ledger = Ledger()
        await #expect(throws: ModelExecutionError.outputLimit) {
            try await provider(incomplete, event: "response.incomplete").generate(request(route, ledger))
        }
        let bills = await ledger.receipts
        try #require(bills.count == 1)
        #expect(bills[0].providerUsage?.charge?.amount == charge?.amount)
        let badCache = valid.replacing(#""cached_tokens":20"#, with: #""cached_tokens":20.00000000000000001"#)
        let uncertain = try await provider(badCache).generate(input)
        #expect(uncertain.inputTokens == 120 && uncertain.outputTokens == 30)
        #expect(uncertain.providerUsage == nil)
    }

    @Test(arguments: Route.allCases)
    func malformedOrMissingUsageCannotSettleAReservation(_ route: Route) async throws {
        for fields in [#""usage":null"#, #""usage":{"input_tokens":3}"#,
                       #""usage":{"input_tokens":-1,"output_tokens":4}"#,
                       #""usage":{"input_tokens":3,"output_tokens":4,"output_tokens":8}"#] {
            let ledger = Ledger()
            let failed = #"{"status":"failed","output":[],\#(fields)}"#
            await #expect(throws: (any Error).self) {
                try await provider(failed, event: "response.failed").generate(request(route, ledger))
            }
            #expect(await ledger.receipts.isEmpty)
        }
    }

    @Test(arguments: Route.allCases)
    func normalResultIsAccountedByItsCallerOnly(_ route: Route) async throws {
        let ledger = Ledger()
        let body = #"{"status":"completed","output":[\#(Self.message)],\#(Self.counts)}"#
        let output = try await provider(body).generate(request(route, ledger))
        #expect(output.text == "Not a command" && output.inputTokens == 117 && output.outputTokens == 31)
        #expect(output.providerUsage?.cacheRead == 27)
        #expect(await ledger.receipts.isEmpty)
    }
}
