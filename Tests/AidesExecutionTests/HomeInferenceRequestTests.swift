import AidesCore
@testable import AidesExecution
import Foundation
import Testing
import Synchronization

struct HomeInferenceRequestTests {
    @Test func localHomeRequestsNeverReachEitherNetworkTransportEvenIfOneLabelIsMissing() async throws {
        let effects = Mutex(0)
        let client = ModelClient(exchange: { _ in
            effects.withLock { $0 += 1 }
            throw CancellationError()
        }, exchangeLines: { _, _ in
            effects.withLock { $0 += 1 }
            throw CancellationError()
        }).checkingDispatch { effects.withLock { $0 += 1 } }
        let endpoint = try #require(URL(string: "https://synthetic.invalid"))
        let ordinary = ModelContext(applicationInstructions: "Compare",
                                    currentMessage: .init(role: .user, text: "Synthetic comparison"))
        let input = ModelContext(applicationInstructions: "Compare",
            currentMessage: .init(role: .user, text: "Synthetic source", localOnly: true))
        let history = ModelContext(applicationInstructions: "Compare",
            history: [.init(role: .assistant, text: "Private draft", localOnly: true)],
            currentMessage: .init(role: .user, text: "Shorter"))
        let references = ordinary.including([.init(.reference, citation: "E1", label: "Task", text: "Local only")],
                                             localOnly: true, removalOrder: [])
        for provider in [ModelProvider.openAI, .chatGPT] {
            for purpose in [HomeInferencePurpose.conversation, .observation] {
                for (context, marked) in [(ordinary, true), (input, false), (history, false), (references, false)] {
                    var request = ModelRequest(provider: provider, endpoint: endpoint, model: "synthetic",
                                               apiKey: "fixture", context: context, maxOutputTokens: 48,
                                               requiresCompleteOutput: true)
                    if marked { request.homePurpose = purpose }
                    let attempt = request
                    await #expect(throws: ModelExecutionError.invalidConfiguration) {
                        try await client.generate(attempt)
                    }
                    await #expect(throws: ModelExecutionError.invalidConfiguration) {
                        try await client.generateStreaming(attempt) { _ in }
                    }
                }
            }
        }
        #expect(effects.withLock { $0 } == 0)
    }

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
