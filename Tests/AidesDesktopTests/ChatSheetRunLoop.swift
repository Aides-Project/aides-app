#if DEBUG
import Foundation

/// Dismissing an AppKit sheet can stop the innermost main run loop. With
/// SwiftPM's async main that can exit the entire runner successfully before
/// the test (or the rest of its suite) finishes. Give sheet interactions a
/// nested loop, entered from a run-loop source outside the main queue.
@MainActor
func withChatSheetRunLoop(_ action: @escaping @MainActor () async throws -> Void) async throws {
    @MainActor final class Completion { var done = false }
    let completion = Completion()
    let scenario = Task { @MainActor in
        defer { completion.done = true }
        try await action()
    }
    try await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    while !completion.done {
                        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
                    }
                }
                continuation.resume()
            }
        }
        try await scenario.value
    } onCancel: {
        scenario.cancel()
    }
}
#endif
