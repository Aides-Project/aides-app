import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct CanvasReplyCheckTests {
    private static func answer(_ header: String, valid: Bool, script: String = "return {state};") -> String {
        let id = valid ? "quantity" : "1malformed"
        return header + "\n" + #"""
        {"summary":"READY-CLAIM","blocks":[{"kind":"canvas","fallback":"READY-CLAIM","payload":{
          "version":1,"title":"Quantity","purpose":"Count","summary":"Change quantity","interaction":"Slide",
          "controls":[{"id":"\#(id)","kind":"slider","label":"Quantity","min":0,"max":5}],
          "initialState":{"quantity":3},"script":"\#(script)"}}]}
        """#
    }

    @Test func compilerOnlyReceivesBoundedScriptAndErrorsStayRedacted() async throws {
        let offer = PresentationOffer(kinds: ["canvas", "markdown"])
        let script = "state.SENSITIVE = ;"
        let candidate = PresentationProposal.parse(Self.answer(offer.header, valid: true, script: script), offer: offer)
        let issue = try await CanvasReplyIssue.check(candidate) { exact in
            #expect(exact == script)
            return .invalid
        }
        #expect(issue == .syntax)
        #expect(issue?.repairInstructions?.contains("SENSITIVE") == false)
        #expect(issue?.message(chinese: true).contains("语法错误") == true)
        #expect(issue?.message(chinese: false).contains("SENSITIVE") == false)
        let badControl = PresentationProposal.parse(Self.answer(offer.header, valid: false), offer: offer)
        let structural = try await CanvasReplyIssue.check(badControl) { _ in
            Issue.record("Invalid structure reached compiler")
            return .valid
        }
        #expect(structural == .structure("controls.id"))
        #expect(CanvasReplyIssue.unavailable.repairInstructions == nil)
        let valid = PresentationProposal.parse(Self.answer(offer.header, valid: true), offer: offer)
        #expect(try await CanvasReplyIssue.check(valid) { _ in .valid } == nil)
        #expect(try await CanvasReplyIssue.check(valid) { _ in .unavailable } == .unavailable)
        let cancelled = Task {
            try await CanvasReplyIssue.check(valid) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return .invalid
            }
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    enum Route: CaseIterable, Sendable {
        case repaired, invalidTwice, failedCorrection, cloud, preview, outOfTime
        case delayedTimer, timerWins, cancelDuringRepair
    }

    /// Real chat and dispatch, intercepted provider/MLX, unsigned test host.
    @Test(.timeLimit(.minutes(1)), arguments: Route.allCases)
    func correctionRespectsOwnershipBudgetAndAccounting(_ route: Route) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "store").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "weights").path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id: "gpt-test", name: "Fixture")] })
        let device = try await service.pair(code: host.createInvite(), name: "Sender").deviceID
        let model: ModelProfile
        let library: LocalModelLibrary
        if route == .cloud {
            let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                       method: .openAIKey, deviceID: device)
            let id = try #require(saved.cloudConnections?.first?.id)
            let enabled = try await service.enableCloudConnection(id, deviceID: device)
            model = try #require(enabled.chatModels.first { $0.kind == .openAI })
            library = service.localModels
        } else {
            library = try await ReviewTestLibrary(root: root, store: service.store).library
            model = try #require(await service.store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        }
        let chat = Chat(title: "Synthetic", role: .task)
        try await service.store.update { $0.app.chats = [chat] }
        let message = NewMessage(text: "Create an interactive canvas with a quantity slider.",
                                 modelID: model.id, approveCloud: route == .cloud, cloudPreferenceRevision: nil,
                                 computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: chat.id, input: message, deviceID: device)
        let claim = try #require(try await service.store.claimQueuedReply())
        let headers = Mutex([String]())
        @Sendable func response(_ instructions: String) throws -> String {
            let header = String(try #require(instructions.split(separator: "\n").first { $0.hasPrefix("AIDES-PRESENTATION/1 ") }))
            let count = headers.withLock { $0.append(header); return $0.count }
            if count == 2 {
                #expect(instructions.contains("controls.id"))
                #expect(!instructions.contains("1malformed") && !instructions.contains("READY-CLAIM"))
                if route == .failedCorrection { throw MLXRuntimeError.contextExceeded }
            }
            return Self.answer(header, valid: route == .preview || (count == 2 && route == .repaired))
        }
        let expired = Mutex(false)
        let client = ModelClient(exchange: { request in
            #expect(route == .cloud)
            let bytes = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let text = try response(try #require(body["instructions"] as? String))
            let answer: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]
            ], "usage": ["input_tokens": 11, "output_tokens": 5]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: answer))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, _, _ in
            #expect(request.context.localOnly && request.provider == .mlx)
            let seed = try #require(request.localCanvasHeader)
            let text = try response(request.context.applicationInstructions)
            #expect(text.hasPrefix(seed.canvasPrefix))
            if headers.withLock({ $0.count }) == 2 {
                if route == .cancelDuringRepair {
                    _ = try await service.store.update { try $0.cancelReply(claim.run.id) }
                }
                if route == .timerWins || route == .delayedTimer {
                    expired.withLock { $0 = true }
                    if route == .timerWins {
                        // Simulate a provider that returns usage despite cancellation.
                        try? await Task.sleep(for: .seconds(2))
                        #expect(Task.isCancelled)
                    }
                    return ModelOutput(text: "Discard this late reply", inputTokens: 11, outputTokens: 5)
                }
            }
            return ModelOutput(text: text, inputTokens: 11, outputTokens: 5)
        })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT, localModels: library, client: client)
        let clock = LookupClock(now: {
            .now + .seconds(route == .outOfTime || expired.withLock({ $0 }) ? 90 : 0)
        }, sleep: { deadline in
            if route == .timerWins {
                while !expired.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
            } else {
                try await Task.sleep(until: deadline, clock: .continuous)
            }
        })
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: ComponentRegistry(workspace: host.directory), clock: clock)
        let status = await runtime.run()
        let state = await service.store.snapshot()
        if route == .cancelDuringRepair {
            #expect(status == .cancelled)
            #expect(state.app.metrics.requests == 2)
            #expect(state.app.chats.first?.messages.count == 1)
            #expect(state.artifacts.isEmpty)
            return
        }
        try #require(status == .completed, "\(state.runs.first?.error ?? "Missing reply")")
        let calls = [Route.cloud, .preview, .outOfTime].contains(route) ? 1 : 2
        let received = route == .failedCorrection ? 1 : calls
        #expect(headers.withLock { $0.count } == calls)
        #expect(headers.withLock { Set($0).count } == calls)
        #expect(state.app.metrics.requests == received)
        #expect(state.app.metrics.inputTokens == 11 * received)
        #expect(state.app.metrics.outputTokens == 5 * received)
        #expect(state.context.traces[claim.run.id]?.calls == received)
        #expect(state.context.traces[claim.run.id]?.inputTokens == 11 * received)
        let messages = try #require(state.app.chats.first?.messages)
        let reply = try #require(messages.last)
        #expect(messages.count == 2 && reply.id == claim.run.id)
        #expect(!reply.text.contains("READY-CLAIM") && !reply.text.contains("1malformed"))
        if route == .repaired || route == .preview {
            #expect(state.artifacts.count == 1)
            #expect(reply.presentation?.blocks.first?.artifact != nil)
            #expect(reply.presentation?.blocks.last?.text == reply.text)
            #expect(reply.text.contains("unverified"))
        } else {
            #expect(reply.text.contains("controls.id"))
            #expect(state.artifacts.isEmpty && reply.presentation == nil)
        }
    }
}
