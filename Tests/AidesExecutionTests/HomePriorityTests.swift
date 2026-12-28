#if canImport(MLX) && DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing

struct HomePriorityTests {
    private static let answer = ModelOutput(text: "ok", inputTokens: 1, outputTokens: 1)

    private func waitForQueue(_ count: Int, in runtime: MLXRuntime) async throws {
        let end = ContinuousClock.now + .seconds(3)
        while await runtime.pendingInferenceCount != count {
            guard ContinuousClock.now < end else { throw CancellationError() }
            await Task.yield()
        }
    }

    @Test func ordinaryWorkRetiresAnActiveHomeQuestionWithoutAcceptingItsPartialAnswer() async throws {
        let runtime = MLXRuntime()
        let (started, ready) = AsyncStream<Void>.makeStream()
        let question = Task {
            try await runtime.withInferenceSlot("local", purpose: .conversation) {
                ready.yield(())
                try? await Task.sleep(for: .seconds(10))
                return Self.answer
            }
        }
        defer { ready.finish(); question.cancel() }
        for await _ in started { break }
        let result = try await runtime.withInferenceSlot("ordinary", purpose: nil) { Self.answer }
        #expect(result.text == "ok")
        do {
            _ = try await question.value
            Issue.record("An interrupted Home question returned a stale answer")
        } catch MLXRuntimeError.modelInUse {}
    }

    @Test func pendingHomeQuestionsYieldToOrdinaryWorkAndNeverInterruptTheirPeers() async throws {
        let runtime = MLXRuntime()
        let (started, ready) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let first = Task {
            try await runtime.withInferenceSlot("ordinary", purpose: nil) {
                ready.yield(())
                for await _ in released { break }
                try Task.checkCancellation()
                return Self.answer
            }
        }
        defer { ready.finish(); release.finish(); first.cancel() }
        for await _ in started { break }
        let (events, event) = AsyncStream<String>.makeStream()
        defer { event.finish() }
        let home = Task {
            try await runtime.withInferenceSlot("home", purpose: .conversation) {
                event.yield("home")
                return Self.answer
            }
        }
        defer { home.cancel() }
        try await waitForQueue(1, in: runtime)
        let approval = Task {
            try await runtime.withInferenceSlot("review", purpose: nil) {
                event.yield("review")
                return Self.answer
            }
        }
        defer { approval.cancel() }
        try await waitForQueue(2, in: runtime)
        do {
            _ = try await runtime.withInferenceSlot("home", purpose: .observation) { Self.answer }
            Issue.record("Observation must decline without taking a slot")
        } catch MLXRuntimeError.modelInUse {}
        release.finish()
        _ = try await (first.value, home.value, approval.value)
        event.finish()
        var order: [String] = []
        for await name in events { order.append(name) }
        #expect(order == ["review", "home"])
        #expect(await runtime.pendingInferenceCount == 0)
    }
}
#endif
