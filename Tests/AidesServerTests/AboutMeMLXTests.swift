#if DEBUG && canImport(MLX)
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import enum MLXLMCommon.Generation
import enum MLXLMCommon.GenerateStopReason
import Testing

struct AboutMeMLXTests {
    enum End: CaseIterable, Sendable {
        case final, truncated, interrupted, steered, cancelled, missing, privateOnly, leakedBoundary, splitBoundary
    }

    // The producer alone is synthetic. Inspect the real claim, selected-name
    // policy, model request, usage receipt and persisted assistant message.
    @Test(arguments: End.allCases)
    func onlyAFinishedAnswerCanBecomeANameDraft(_ end: End) async throws {
        let row = AboutMeGatewayTests.Row(id: "fixture", kind: "draft", language: "en",
            userText: "Introduce me.", profileWrites: ["Aspen"], selectedRevision: 1,
            replayUsedSelection: false, route: "localReply")
        let receipt = try await AboutMeGatewayTests().evaluate(row) { f in
            let store = f.service.store
            let library = try await ReviewTestLibrary(root: f.root, store: store)
            let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
                localGenerate: { request, _, emit in
                    #expect(request.requiresCompleteOutput)
                    #expect(MLXRuntime.templateOptions(for: request)?["enable_thinking"] as? Bool == false)
                    #expect(request.localDraft == nil && request.context.localOnly)
                    let events = AsyncStream<Generation> { stream in
                        defer { stream.finish() }
                        stream.yield(.reasoning("HIDDEN_FIXTURE"))
                        if end == .leakedBoundary { stream.yield(.chunk("INVALID_FIXTURE</think>")) }
                        if end == .splitBoundary {
                            stream.yield(.chunk("<thi"))
                            stream.yield(.chunk("nk>INVALID_FIXTURE"))
                        }
                        if end != .privateOnly { stream.yield(.chunk("I’m Aspen.")) }
                        guard end != .missing else { return }
                        let stop: GenerateStopReason = switch end {
                        case .truncated: .length
                        case .interrupted: .interrupted
                        case .steered: .steered
                        case .cancelled: .cancelled
                        default: .stop
                        }
                        stream.yield(.info(.init(promptTokenCount: 42, generationTokenCount: 9,
                                                 promptTime: 0, generationTime: 0, stopReason: stop)))
                    }
                    return try await MLXRuntime.consume(events, worker: Task {}, request: request,
                                                        promptTokens: 42, onText: emit)
                })
            let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                       localModels: library.library, client: client)
            return (model, gateway)
        }
        #expect(receipt.accepted && receipt.localCalls == 1 && receipt.cloudCalls == 0)
        let draft = try #require(receipt.draft)
        #expect(receipt.completed == (end == .final))
        #expect(draft.committed == (end == .final))
        #expect(draft.characters == (end == .final ? "I’m Aspen.".count : 0))
        #expect(!draft.containsMarker)
        #expect(draft.settledCalls == (end == .missing ? 0 : 1))
        #expect(draft.outputTokens == (end == .missing ? 0 : 9))
    }
}
#endif
