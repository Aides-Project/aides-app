#if DEBUG && canImport(MLX)
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import enum MLXLMCommon.Generation
import Testing

/// Only the token producer is synthetic. The claim, dispatch reservation,
/// projected reply, pairing and durable model ledger are real.
struct LocalUsageReceiptTests {
    enum End: CaseIterable, Sendable {
        case finished, missing, empty, truncated, partial, interrupted, cancelled, unclosed, revoked
        case bareJSON, wrongHeader, embeddedHeader, headerOnly, partialProposal, closedPrefix
        var reachedLimit: Bool {
            switch self {
            case .truncated, .partial, .bareJSON, .wrongHeader, .embeddedHeader, .headerOnly, .partialProposal, .closedPrefix: true
            default: false
            }
        }
        var displayFallback: Bool { self == .partialProposal || self == .closedPrefix }
    }

    @Test(arguments: End.allCases)
    func settledOnlyForAnActualLocalCompletion(_ end: End) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let message = NewMessage(text: "Write a greeting.", modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: message, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                #expect(request.requiresCompleteOutput == (end == .truncated))
                if end == .revoked { _ = try await f.service.revoke(f.peer, deviceID: f.owner) }
                let header = try #require(request.presentationFallbackHeader)
                let fragment = #"{"summary":"Unfinished","blocks":["#
                let chunk: String = switch end {
                case .bareJSON: fragment
                case .wrongHeader: PresentationHeader().line + "\n" + fragment
                case .embeddedHeader: "Hello!\n" + header + "\n" + fragment
                case .headerOnly: header
                case .partialProposal: header + "\n" + fragment
                case .closedPrefix: header + "\r\n" + fragment +
                    #"{"kind":"markdown","text":"Text","fallback":"Text"}]}"#
                default: "Hello!"
                }
                let events = AsyncStream<Generation>.makeStream()
                let worker = Task {
                    defer { if end != .unclosed { events.continuation.finish() } }
                    events.continuation.yield(.reasoning("hidden fixture"))
                    if end == .missing { return }
                    if end == .cancelled || end == .unclosed {
                        // The real MLX worker emits its count *after* cancellation.
                        try? await Task.sleep(for: .seconds(3))
                        #expect(Task.isCancelled)
                        if end == .unclosed { return }
                    } else if end != .empty {
                        events.continuation.yield(.chunk(chunk))
                    }
                    events.continuation.yield(.info(.init(promptTokenCount: 53, generationTokenCount: 9,
                        promptTime: 0, generationTime: 0, stopReason: (end == .cancelled || end == .interrupted) ? .cancelled :
                            (end.reachedLimit ? .length : .stop))))
                    if end.reachedLimit || end == .finished {
                        // No second envelope may alter settled usage or content.
                        events.continuation.yield(.chunk("Late text"))
                        events.continuation.yield(.info(.init(promptTokenCount: 53, generationTokenCount: 29,
                            promptTime: 0, generationTime: 0, stopReason: .stop)))
                    }
                }
                if end == .cancelled || end == .unclosed {
                    _ = try await f.service.cancelTask(claim.run.id, deviceID: f.owner)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return try await MLXRuntime.consume(events.stream, worker: worker, request: request,
                                                     promptTokens: 53) { text in
                    #expect(text == chunk)
                    await emit(text)
                }
            })
        var gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library.library, client: client)
        gateway.completeBenchmarkReply = end == .truncated
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: f.service.jobs.notifications,
            registry: .init(workspace: f.service.host.directory), useLoop: true)
        let status = await Task { await runtime.run() }.value
        let state = await store.snapshot()
        let calls = state.context.calls.filter { $0.value.taskID == claim.run.id && $0.value.purpose == .reply }
        try #require(calls.count == 1)
        let (id, call) = try #require(calls.first)
        #expect(call.dispatchedAt != nil)
        let answer = state.app.chats.first?.messages.first { $0.id == claim.run.id }
        // A partial response may have been previewed, but a later stop
        // cannot turn its first length receipt into a completed reply.
        if end.displayFallback {
            let shown = try #require(answer)
            #expect(shown.text == "This response could not be displayed. Try again or ask for plain text.")
            #expect(!shown.text.contains("Unfinished") && !shown.text.contains(PresentationHeader.marker))
        } else {
            #expect(answer?.text == (end == .finished ? "Hello!" : nil))
        }
        let stopped = end == .cancelled || end == .unclosed || end == .revoked
        #expect(status == (stopped ? .cancelled : (end == .finished || end.displayFallback) ? .completed : .failed))
        if end == .missing || end == .unclosed {
            #expect(call.receivedAt == nil && call.inputTokens == nil && call.outputTokens == nil)
            #expect(state.app.metrics.requests == 0)
            return
        }
        #expect(call.receivedAt != nil && call.inputTokens == 53 && call.outputTokens == 9)
        var copy = state
        let accepted = copy.receiveUsage(id, for: claim.owner, inputTokens: 100, outputTokens: 50, networkBytes: 0)
        #expect(!accepted && copy.app.metrics.requests == 1)
        #expect(copy.app.metrics.inputTokens == 53 && copy.app.metrics.outputTokens == 9)
    }
}
#endif
