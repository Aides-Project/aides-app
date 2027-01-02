import AidesCore
@testable import AidesExecution
import Foundation
import Testing

struct GenerationBudgetTests {
    @Test(arguments: [true, false], [true, false])
    func responsesUseTheAdmittedBudget(_ functions: Bool, _ providerDefault: Bool) async throws {
        let client = ModelClient(exchange: { request in
            let bytes = try #require(request.httpBody)
            let wire = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            if providerDefault { #expect(wire["max_output_tokens"] == nil) }
            else { #expect(wire["max_output_tokens"] as? Int == 512) }
            #expect(wire["store"] as? Bool == false)
            #expect((wire["tools"] != nil) == functions)
            let response = #"{"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Done"}]}],"usage":{"input_tokens":72,"output_tokens":4}}"#
            return HTTPPayload(statusCode: 200, body: Data(response.utf8))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unexpectedResponse })
        var context = ModelContext(applicationInstructions: "Use only offered actions.",
                                   currentMessage: .init(role: .user, text: "Check."))
        if functions {
            context.responseFunctions = ResponseFunctions(tools: [
                .object(["type": .string("function"), "name": .string("open_url")])
            ], replay: [:])
        }
        var request = ModelRequest(provider: .openAI, endpoint: URL(string: "https://api.openai.com/v1")!,
            model: "synthetic", apiKey: "fixture", context: context, maxOutputTokens: 512,
            cloudMethod: .openAIKey, requiresCompleteOutput: true)
        request.rejectsProviderRefusal = true
        request.generationBudget = providerDefault ? .providerDefault : .fixed
        let result = try await client.generate(request)
        #expect(result.text == "Done" && result.inputTokens == 72 && result.outputTokens == 4)
        request.generationBudget = .localWindow(8_192)
        #expect(throws: ModelExecutionError.invalidConfiguration) { try request.validate() }
    }

    @Test func onlyHomeConversationMayUseItsExactWindow() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/synthetic-generation-window")
        let location = MLXModelLocation(modelID: "fixture", directory: directory, supportsImages: false,
                                        weightBytes: 1, contextLength: 8_192, keepLoaded: false)
        let context = ModelContext(applicationInstructions: "Local.",
            currentMessage: .init(role: .user, text: "Synthetic.", localOnly: true))
            .including([.init(.reference, citation: "R1", label: "A", text: "One"),
                        .init(.reference, citation: "R2", label: "B", text: "Two")],
                       localOnly: true, removalOrder: [])
        var request = ModelRequest(provider: .mlx, endpoint: directory, model: location.modelID, context: context,
                                   maxOutputTokens: 48, localModel: location, requiresCompleteOutput: true,
                                   greedyLocalDecoding: true)
        request.homePurpose = .observation
        try request.validate()
        request.generationBudget = .localWindow(8_192)
        #expect(throws: ModelExecutionError.invalidConfiguration) { try request.validate() }
        request.homePurpose = .conversation
        try request.validate()
        for wrong in [ModelRequest.GenerationBudget.providerDefault, .localWindow(8_191), .localWindow(8_193)] {
            request.generationBudget = wrong
            #expect(throws: ModelExecutionError.invalidConfiguration) { try request.validate() }
        }
    }
}
