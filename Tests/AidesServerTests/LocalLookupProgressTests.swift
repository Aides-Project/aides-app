import AidesCore
import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct LocalLookupProgressTests {
    @Test func activityIsLocalToTheInferenceAndCannotResurrectALateResult() async throws {
        let start = ContinuousClock.now
        let elapsed = Mutex(Duration.zero)
        let clock = LookupClock(now: { start + elapsed.withLock { $0 } },
                                sleep: { until in elapsed.withLock { $0 = start.duration(to: until) } })
        let active = LocalLookupWatch(clock: clock)
        let idle = LocalLookupWatch(clock: clock)
        LocalGenerationProgress.$observer.withValue({ active.advanced() }) {
            for _ in 0..<8 {
                elapsed.withLock { $0 += .seconds(20) }
                LocalGenerationProgress.advanced()
            }
        }
        #expect(active.deadline == start + .seconds(220))
        #expect(idle.deadline == start + .seconds(60))
        idle.advanced()
        #expect(idle.deadline == start + .seconds(60))
        elapsed.withLock { $0 = .seconds(200) }
        LocalGenerationProgress.advanced()
        #expect(active.deadline == start + .seconds(220))
        await #expect(throws: LookupTimedOut.self) { try await active.waitForInactivity() }
        #expect(elapsed.withLock { $0 } == .seconds(220))
        active.advanced()
        #expect(active.deadline == start + .seconds(220))
    }

    @Test func aStalledWaitRespondsToCancellationWithoutExtendingTheWindow() async {
        let idle = LocalLookupWatch(clock: .init())
        let initial = idle.deadline
        let waiting = Task { try await idle.waitForInactivity() }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(idle.deadline == initial)
    }

    @Test func installedCeilingOnlyNarrowsTheMatchingModel() {
        let local = ModelProfile(name: "Small", kind: .mlx, endpoint: "", model: "synthetic")
        let other = ModelProfile(name: "Other", kind: .mlx, endpoint: "", model: "synthetic")
        var explicit = local
        explicit.contextLength = 8_192
        var larger = local
        larger.contextLength = 98_304
        func size(_ profile: ModelProfile) -> Int { ContextBudget(model: profile, purpose: .lookup).limit }
        let initial = size(local)
        let narrowed = ContextPurpose.lookup.inputLimit(contextLength: 16_384, local: true)
        ContextBudget.$localCeiling.withValue(.init(id: local.id, variant: local.model, window: 16_384)) {
            #expect(size(local) == narrowed && narrowed < initial)
            #expect(size(other) == initial)
            #expect(size(explicit) < narrowed)
            #expect(size(larger) == narrowed)
        }
        ContextBudget.$localCeiling.withValue(.init(id: local.id, variant: local.model, window: 131_072)) {
            #expect(size(local) == initial)
            #expect(size(larger) == ContextPurpose.lookup.inputLimit(contextLength: 98_304, local: true))
        }
        ContextBudget.$localCeiling.withValue(.init(id: local.id, variant: "different", window: 16_384)) {
            #expect(size(larger) == ContextPurpose.lookup.inputLimit(contextLength: 98_304, local: true))
        }
        #expect(size(local) == initial && local.contextLength == nil)
    }
}
