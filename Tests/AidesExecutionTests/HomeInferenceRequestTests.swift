import AidesCore
@testable import AidesExecution
import Foundation
import Testing

struct HomeInferenceRequestTests {
    @Test func homeCannotUseAnotherProviderOrPrivilegedModelFeatures() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/aides-home-synthetic-model")
        let model = MLXModelLocation(modelID: "synthetic", directory: directory, supportsImages: false,
                                     weightBytes: 1, contextLength: 1_024, keepLoaded: false)
        let context = ModelContext(applicationInstructions: "Assess",
                                   currentMessage: .init(role: .user, text: "Evidence", localOnly: true))
            .including([.init(.reference, citation: "E1", label: "Event", text: "Moved earlier"),
                        .init(.reference, citation: "E2", label: "Task", text: "Waiting")],
                       localOnly: true, removalOrder: [])
        func request(provider: ModelProvider = .mlx, input: ModelContext? = nil, limit: Int = 48) -> ModelRequest {
            var request = ModelRequest(provider: provider, endpoint: directory, model: model.modelID, context: input ?? context,
                                       maxOutputTokens: limit, localModel: provider == .mlx ? model : nil,
                                       requiresCompleteOutput: true, greedyLocalDecoding: provider == .mlx)
            request.homePurpose = .observation
            return request
        }
        try request().validate()
        for provider in [ModelProvider.stub, .openAI, .chatGPT] {
            #expect(throws: ModelExecutionError.invalidConfiguration) { try request(provider: provider).validate() }
        }
        #expect(throws: ModelExecutionError.invalidConfiguration) { try request(limit: 49).validate() }
        let unauthorized = context.including([.init(.skill, citation: "S", label: "Skill", text: "Run")],
                                             localOnly: true, removalOrder: [])
        #expect(throws: ModelExecutionError.invalidConfiguration) { try request(input: unauthorized).validate() }
        let ordinary = ModelContext(applicationInstructions: "Reply", currentMessage: .init(role: .user, text: "Hi"))
        #expect(throws: ModelExecutionError.invalidConfiguration) { try request(input: ordinary).validate() }
    }
}
