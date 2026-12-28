#if DEBUG
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct HomeCompetitionTests {
    @Test func theArmsStartAtRealWeightReadsOrGenerationInsteadOfSleeping() {
        let cold = HomeCompetition.Meter()
        #expect(!cold.record(.weights(0, 1_024), for: .cold))
        #expect(cold.record(.weights(128, 1_024), for: .cold))
        #expect(!cold.record(.weights(256, 1_024), for: .cold))
        #expect(!cold.record(.generated(100), for: .cold))
        let hot = HomeCompetition.Meter()
        #expect(!hot.record(.weights(128, 1_024), for: .hot))
        #expect(hot.record(.generated(128), for: .hot))
        #expect(!hot.record(.visible, for: .hot))
        #expect(!hot.record(.completion(128, 1, cancelled: true), for: .hot))
        let outcome = hot.finish(error: "cancelled")
        #expect(outcome.firstTextMS != nil && outcome.inputTokens == 128 && outcome.outputTokens == 1)
        #expect(outcome.stopped == true && outcome.error == "cancelled")
    }

    @Test func ordinaryWorkCanInterruptAHomeQuestionDuringPrefill() {
        let front = HomeCompetition.Meter()
        front.record(.preempt)
        let back = HomeCompetition.Meter()
        #expect(back.record(.prefill(21_000), for: .prefill))
        #expect(HomeCompetition.interrupted(.prefill, front.finish(), back.finish(error: "modelInUse")))
        #expect(!HomeCompetition.interrupted(.prefill, front.finish(), back.finish(error: "timeout")))
        back.record(.generated(21_000))
        #expect(!HomeCompetition.interrupted(.prefill, front.finish(), back.finish(error: "modelInUse")))
    }

    @Test func aCancelledPrefillDoesNotInventAZeroTokenReceipt() {
        let meter = HomeCompetition.Meter()
        meter.record(.weights(128, 1_024))
        meter.record(.loaded)
        meter.record(.prefill(301))
        let result = meter.finish(error: "cancelled")
        #expect(result.prefillMS != nil && result.inputTokens == 301)
        #expect(result.outputTokens == nil && result.stopped == nil)
    }

    @Test func finishingAFullLoadAfterCancellationIsNotEarlyInterruption() {
        let front = HomeCompetition.Meter()
        front.record(.preempt)
        let foreground = front.finish()
        let full = HomeCompetition.Meter()
        full.record(.weights(1_024, 1_024))
        full.record(.loaded)
        let late = full.finish(error: "cancelled")
        #expect(!HomeCompetition.interrupted(.cold, foreground, late))
        let partial = HomeCompetition.Meter()
        partial.record(.weights(128, 1_024))
        let stopped = partial.finish(error: "cancelled")
        #expect(HomeCompetition.interrupted(.cold, foreground, stopped))
        let busy = partial.finish(error: "modelInUse")
        #expect(HomeCompetition.interrupted(.cold, foreground, busy))
        #expect(busy.inputTokens == 0 && busy.outputTokens == 0)
        #expect(!HomeCompetition.interrupted(.cold, foreground, full.finish(error: "modelInUse")))
        #expect(!HomeCompetition.interrupted(.cold, HomeCompetition.Meter().finish(), stopped))
        #expect(!HomeCompetition.interrupted(.hot, foreground, stopped))
        #expect(!HomeCompetition.interrupted(.soloHot, foreground, nil))
    }

    @Test func countOnlyTheWorkersConfirmedCancellationAsAHardwareInterruption() {
        let front = HomeCompetition.Meter()
        front.record(.preempt)
        let foreground = front.finish()
        let tokenLoop = HomeCompetition.Meter()
        tokenLoop.record(.generated(230))
        #expect(!HomeCompetition.interrupted(.hot, foreground, tokenLoop.finish(error: "cancelled")))
        tokenLoop.record(.completion(230, 3, cancelled: true))
        #expect(HomeCompetition.interrupted(.hot, foreground, tokenLoop.finish(error: "cancelled")))
        #expect(!HomeCompetition.interrupted(.hot, foreground, tokenLoop.finish(error: "timeout")))
        #expect(!HomeCompetition.interrupted(.cold, foreground, tokenLoop.finish(error: "cancelled")))
    }
}
#endif
