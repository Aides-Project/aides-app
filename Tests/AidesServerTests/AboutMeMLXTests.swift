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
        case final, separated, truncated, interrupted, steered, cancelled, missing, privateOnly, leakedBoundary, splitBoundary
    }

    // The producer alone is synthetic. Inspect the real claim, selected-name
    // policy, model request, usage receipt and persisted assistant message.
    @Test(arguments: End.allCases)
    func onlyAFinishedAnswerCanBecomeANameDraft(_ end: End) async throws {
        let row = AboutMeGatewayTests.Row(id: "fixture", kind: "draft", language: "en",
            userText: "Introduce me.", profileWrites: ["Aspen"], selectedRevision: 1,
            replayUsedSelection: false, route: "localReply")
        var privateAnswers = [String]()
        let receipt = try await AboutMeGatewayTests().evaluate(row, legacy: .accepted, using: { f in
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
                        if end == .separated || end == .privateOnly { stream.yield(.reasoning("HIDDEN_FIXTURE")) }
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
        }, privateFinal: { privateAnswers.append($0) })
        #expect(receipt.accepted && receipt.localCalls == 1 && receipt.cloudCalls == 0)
        let draft = try #require(receipt.draft)
        let finished = end == .final || end == .separated
        #expect(receipt.completed == finished)
        #expect(draft.committed == finished)
        #expect(draft.characters == (finished ? "I’m Aspen.".count : 0))
        // A separately routed thought may leave a valid final message, but
        // offline export conservatively excludes even that mixed stream.
        #expect(privateAnswers == (end == .final ? ["I’m Aspen."] : []))
        let encoded = String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)
        #expect(!encoded.contains("Aspen") && !encoded.contains("FIXTURE"))
        #expect(!draft.containsMarker)
        #expect(draft.settledCalls == (end == .missing ? 0 : 1))
        #expect(draft.outputTokens == (end == .missing ? 0 : 9))
    }

    @Test func noSyntheticReceiverOrRejectedRequestCanExport() async throws {
        for (kind, route, selected) in [("hostOnly", "localReply", 1), ("draft", "cloudReply", 0),
                                        ("draft", "localReply", 1)] {
            let row = AboutMeGatewayTests.Row(id: "control", kind: kind, language: "en", userText: "Hello",
                profileWrites: kind == "draft" ? ["Ash", nil] : ["Ash"], selectedRevision: selected == 0 ? nil : selected,
                replayUsedSelection: false, route: route)
            var exported = false
            _ = try await AboutMeGatewayTests().evaluate(row, privateFinal: { _ in exported = true })
            #expect(!exported)
        }
    }
}
#endif
