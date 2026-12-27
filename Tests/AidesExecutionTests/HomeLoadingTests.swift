#if canImport(MLX)
@testable import AidesExecution
import Foundation
import MLXLMCommon
import Testing

struct HomeLoadingTests {
    @Test func cancellationReachesTheSynchronousWeightReaderWithoutLeakingIntoOtherTasks() async throws {
        #expect(InterruptibleWeightLoading.check == nil)
        let (started, ready) = AsyncStream<Void>.makeStream()
        let loading = Task {
            defer { ready.finish() }
            try await MLXRuntime.loadWhileIdle {
                let check = try #require(InterruptibleWeightLoading.check)
                try check()
                ready.yield(())
                do { try await Task.sleep(for: .seconds(10)) } catch is CancellationError {}
                // The weight loader deliberately runs on a Dispatch queue.
                // Its Task.isCancelled is independent of the caller.
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                    DispatchQueue.global().async {
                        done.resume(with: Result { try check() })
                    }
                }
            }
        }
        for await _ in started { break }
        #expect(InterruptibleWeightLoading.check == nil)
        loading.cancel()
        await #expect(throws: CancellationError.self) { try await loading.value }
        #expect(InterruptibleWeightLoading.check == nil)
    }
}
#endif
