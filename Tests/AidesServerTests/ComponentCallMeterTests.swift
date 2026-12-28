#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// These receivers exercise production deadlines and accounting without a model.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct ComponentCallMeterTests {
    typealias Fixture = RealComponentFixture

    private func original(_ receiver: @escaping ModelClient.LocalGenerate) async throws -> Fixture.RunReport {
        try await Fixture.isolated { f in
            let item = try await f.install(.tasks)
            let store = f.service.store
            let library = try await ReviewTestLibrary(root:f.service.host.directory.deletingLastPathComponent(),store:store)
            let model = try #require((await store.snapshot()).app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
            return try await f.worker(item,goal:.named,model:model,library:library.library,inference:receiver)
        }
    }

    @Test func stoppedDraftAccountsForItsUsage() async throws {
        let result = try await original { request,_,_ in
            if request.maxOutputTokens == ContextPurpose.lookup.outputLimit {
                MLXCompetitionEvent.report?(.prefill(43))
                MLXCompetitionEvent.report?(.completion(43,7,cancelled:false))
                MLXRuntime.reviewAnswerBoundary?(true)
                return ModelOutput(text:#"{"action":"answer"}"#,inputTokens:43,outputTokens:7)
            }
            let count = request.maxOutputTokens
            MLXCompetitionEvent.report?(.completion(73,count,cancelled:false))
            throw StoppedLocalDraft(inputTokens:73,outputTokens:count,reachedLimit:true)
        }
        let metrics = try #require(result.measurements)
        let first = try #require(metrics.calls.first)
        #expect(first.purpose == "lookup" && first.complete && first.disablesThinking)
        #expect(first.verifiedEnd && !first.greedy && first.requestedLimit == 512)
        let last = try #require(metrics.calls.last)
        #expect(last.purpose == "reply" && last.requestedLimit == 2048 && !last.greedy)
        #expect(last.outcome == "output-limit" && last.usage == "stopped-draft" && !last.verifiedEnd)
        #expect(last.inputTokens == 73 && last.outputTokens == 2048)
        let accounted = try #require(metrics.host.last)
        #expect(accounted.received && accounted.inputTokens == 73 && accounted.outputTokens == 2048)
        #expect(!result.assistant)
        #expect(!metrics.timers.isEmpty && metrics.timers.allSatisfy { !$0.fired })
        #expect(result.termination == ["returned","output-limit"])
    }

    @Test func actualLookupTimerCancelsOnlyTheLookup() async throws {
        let result = try await original { request,_,_ in
            if request.maxOutputTokens == ContextPurpose.lookup.outputLimit {
                // No manual timeout or artificial clock. Only the host cancels this sleep.
                try await Task.sleep(for:LookupLimits.callDuration + .seconds(3))
                throw ModelExecutionError.rejected
            }
            MLXCompetitionEvent.report?(.completion(80,9,cancelled:false))
            MLXRuntime.reviewAnswerBoundary?(false)
            MLXRuntime.reviewAnswerBoundary?(true)
            return ModelOutput(text:"Synthetic fallback.",inputTokens:80,outputTokens:9)
        }
        let metrics = try #require(result.measurements)
        #expect(metrics.timers.contains { $0.fired })
        let first = try #require(metrics.calls.first)
        #expect(first.outcome == "cancelled" && first.cancelled)
        #expect(first.inputTokens == nil && first.outputTokens == nil && first.usage == "unreported")
        let answer = try #require(metrics.calls.last)
        #expect(answer.purpose == "reply" && answer.outcome == "returned")
        #expect(answer.lastBoundary == true && answer.boundaryRejected && !answer.verifiedEnd)
        #expect(result.events.contains { $0.hasSuffix("/limit") })
    }

    @Test func noFreeTextOrFabricatedCompletion() async throws {
        #expect(ComponentCallMeter.classify(MLXRuntimeError.contextExceeded) == "context-limit")
        #expect(ComponentCallMeter.classify(ModelExecutionError.rejected) == "rejected")
        #expect(ComponentCallMeter.classify(URLError(.timedOut)) == "timeout")
        #expect(ComponentCallMeter.classify(StorageError("test-sensitive")) == "other")
        let question = ComponentInputTrial(id:"isolated",question:"可以简单问个问题吗？",skill:nil,
            missing:nil,correction:nil,correctionAt:nil,proposals:nil)
        let report = try await Fixture.isolated { f in
            let store = f.service.store
            let library = try await ReviewTestLibrary(root:f.service.host.directory.deletingLastPathComponent(),store:store)
            let model = try #require((await store.snapshot()).app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
            return try await question.run(f,model:model,library:library.library) { _,_,_ in
                throw StoppedLocalDraft(inputTokens:123,outputTokens:21,reachedLimit:false)
            }
        }
        let data = String(decoding:try JSONEncoder().encode(report),as:UTF8.self)
        #expect(!data.contains(question.question))
        let metrics = try #require(report.measurements)
        let call = try #require(metrics.calls.last)
        #expect(call.outcome == "unaccepted-draft" && !call.verifiedEnd && call.lastBoundary == nil)
        #expect(call.cancelledCompletion == nil && call.outputTokens == 21)
        #expect(metrics.host.last?.outputTokens == 21)
    }
}
#endif
