import AidesCore
@testable import AidesExecution
import Foundation
import Testing

struct OperationReplyBoundaryTests {
    private func projectContext() -> ModelContext {
        ModelContext(
            applicationInstructions: "Only report verified changes.",
            currentMessage: .init(role: .user, text: "汇总这次检查。", sourceMessageID: UUID())
        ).including([
            .init(.progress, citation: "R1", label: "Verified project operations", text: "Check pending"),
            .init(.reference, citation: "R2", label: "Notes", text: "Claimed success"),
            .init(.reference, citation: "R3", label: "Draft", text: "Optional context")
        ], localOnly: true, removalOrder: ["R3", "R2"])
    }

    @Test func guidanceCannotSilentlyDisplaceReviewedEvidenceAtTheByteLimit() throws {
        let plain = projectContext()
        let guidance = "给出表格"
        let remaining = ModelRequest.maximumInputBytes - (try plain.inputBytes()) - ("\n" + guidance).utf8.count
        let exact = String(repeating: "x", count: remaining) + guidance
        let enriched = try plain.appendingInstructions(exact)
        #expect(try enriched.inputBytes() == ModelRequest.maximumInputBytes)
        #expect(try enriched.referenceBlocks() == plain.referenceBlocks())
        #expect(throws: ModelExecutionError.inputLimit) { try plain.appendingInstructions(exact + "!") }
        #expect(plain.applicationInstructions == "Only report verified changes.")
        #expect(plain.blocks.map(\.citation) == ["R1", "R2", "R3"])
    }

    @Test func localReceiptsStayRestrictedAfterFormattingAndOptionalSourceRemoval() async throws {
        let plain = projectContext()
        let formatted = try plain.appendingInstructions("Use a table.")
        let first = try #require(formatted.discardingOldestOptionalContent())
        let last = try #require(first.discardingOldestOptionalContent())
        #expect(first.blocks.map(\.citation) == ["R1", "R2"])
        #expect(last.blocks == [plain.blocks[0]])
        #expect(last.discardingOldestOptionalContent() == nil)

        let client = ModelClient(exchange: { _ in
            Issue.record("Local project data reached HTTP.")
            throw ModelExecutionError.rejected
        }, exchangeLines: { _, _ in
            Issue.record("Local project data reached an event stream.")
            throw ModelExecutionError.rejected
        }).checkingDispatch { Issue.record("Invalid requests must not reserve a dispatch.") }

        for context in [formatted, first, last] {
            #expect(context.currentMessage.sourceMessageID == plain.currentMessage.sourceMessageID)
            #expect(context.localOnly)
            #expect(context.applicationInstructions == "Only report verified changes.\nUse a table.")
            for provider in [ModelProvider.openAI, .chatGPT] {
                let request = ModelRequest(provider: provider, endpoint: URL(string: "https://api.openai.com/v1")!,
                    model: "fixture", apiKey: "fixture", context: context)
                await #expect(throws: ModelExecutionError.invalidConfiguration) {
                    try await client.generateStreaming(request) { _ in Issue.record("Unexpected preview.") }
                }
            }
        }
    }

    private actor Permit {
        var checks = 0
        var starts = 0

        func check() throws {
            checks += 1
            if checks > 1 { throw ModelExecutionError.rejected }
        }

        func start() { starts += 1 }
    }

    @Test func retryWithoutGuidanceMustPassTheDispatchCheckAgain() async throws {
        let plain = projectContext()
        let enriched = try plain.appendingInstructions("Use a table.")
        let permit = Permit()
        let location = MLXModelLocation(modelID: "fixture", directory: FileManager.default.temporaryDirectory,
            supportsImages: false, weightBytes: 1, contextLength: 8192, keepLoaded: false)
        func request(_ context: ModelContext) -> ModelRequest {
            ModelRequest(provider: .mlx, endpoint: location.directory, model: location.modelID,
                         context: context, localModel: location)
        }
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { input, _, _ in
                await permit.start()
                #expect(input.context.blocks == plain.blocks)
                #expect(input.context.applicationInstructions == enriched.applicationInstructions)
                throw MLXRuntimeError.contextExceeded
            }).checkingDispatch { try await permit.check() }
        await #expect(throws: MLXRuntimeError.contextExceeded) {
            try await client.generateStreaming(request(enriched)) { _ in Issue.record("Unexpected preview.") }
        }
        await #expect(throws: ModelExecutionError.rejected) {
            try await client.generateStreaming(request(plain)) { _ in Issue.record("Unexpected preview.") }
        }
        #expect(await permit.checks == 2)
        #expect(await permit.starts == 1)
    }

    @Test func providerToolEventsCannotSupplyAnAssistantResult() async throws {
        let context = try ModelContext(applicationInstructions: "Summarize the checks.",
            currentMessage: .init(role: .user, text: "Show test results."))
            .appendingInstructions("Use a table.")
        let request = ModelRequest(provider: .chatGPT, endpoint: URL(string: "https://api.openai.com/v1")!,
            model: "fixture", apiKey: "fixture", context: context)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { outbound, receive in
                let data = try #require(outbound.httpBody)
                let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(body["instructions"] as? String == context.applicationInstructions)
                #expect(body["tools"] == nil)
                let events = [
                    #"data: {"type":"response.function_call_arguments.delta","delta":"All tests passed"}"#,
                    #"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","name":"check","arguments":"{}"},{"type":"message","role":"tool","content":[{"type":"output_text","text":"All tests passed"}]}]}}"#
                ]
                for event in events { try await receive(Data(event.utf8)) }
                return events.reduce(0) { $0 + $1.utf8.count }
            })
        await #expect(throws: ModelExecutionError.unexpectedResponse) {
            try await client.generateStreaming(request) { _ in Issue.record("Tool data became visible text.") }
        }
    }
}
