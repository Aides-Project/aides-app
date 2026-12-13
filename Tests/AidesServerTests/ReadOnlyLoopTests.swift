import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ReadOnlyLoopTests {
    @Test func timeAndQuotaAreIndependentOfSavedProgress() throws {
        let start = ContinuousClock.now
        let end = start + .seconds(35)
        var loop = ReadOnlyLoop()
        func next(_ seconds: Int, calls: Int = 0, reads: Int = 0) -> ReadOnlyLoop.Action {
            loop.next(eligible: true, consumed: calls, reads: reads, now: start + .seconds(seconds), deadline: end)
        }
        #expect(next(0) == .lookup(until: start + .seconds(12)))
        #expect(next(32, calls: 2, reads: 5) == .lookup(until: end))
        #expect(next(35) == .answer)
        #expect(next(0, calls: 3) == .answer)
        #expect(next(0, reads: 6) == .answer)
        #expect(loop.next(eligible: false, consumed: 0, reads: 0, now: start, deadline: end) == .answer)
        let partial = BatchObservation(answer: false, duplicateOnly: false, gained: true,
                                       adjusted: false, verified: 1, missing: 1)
        let phase = loop.observe(partial)
        #expect(phase == .gap)
        loop = try AppJSON.decoder().decode(ReadOnlyLoop.self, from: AppJSON.encoder().encode(loop))
        #expect(next(2, calls: 3) == .answer)
        let adjusted = loop.observe(.init(answer: false, duplicateOnly: false, gained: true,
                                          adjusted: true, verified: 2, missing: 0))
        #expect(adjusted == .adjusted)
        #expect(next(4) == .answer)
    }

    @Test func absenceIsNotEvidenceAndFallbackCannotResetTheLoop() {
        var loop = ReadOnlyLoop()
        let gap = BatchObservation(answer: false, duplicateOnly: false, gained: false, adjusted: false,
                                   verified: 0, missing: 1)
        _ = loop.observe(gap)
        #expect(!loop.finished)
        _ = loop.observe(gap)
        #expect(loop.finished && loop.verified == 0 && loop.missing == 1)
        var repeated = ReadOnlyLoop()
        _ = repeated.observe(.init(answer: false, duplicateOnly: true, gained: false,
                                   adjusted: false, verified: 1, missing: 0))
        #expect(repeated.finished)
        var fallback = ReadOnlyLoop()
        let first = fallback.beginFallback()
        let again = fallback.beginFallback()
        #expect(first && !again && fallback.finished)
    }
}
