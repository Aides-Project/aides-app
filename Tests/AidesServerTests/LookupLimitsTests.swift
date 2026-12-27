import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct LookupLimitsTests {
    @Test func parserRejectsBatchesOutsideAdvertisedBounds() throws {
        #expect(Lookup.rules.contains("1 to 3 reads"))
        #expect(Lookup.rules.contains("one proposal for approval"))
        for count in 0...4 {
            let entries = Array(repeating: #"{"op":"list_resources"}"#, count: count).joined(separator: ",")
            let output = #"{"requests":[\#(entries)]}"#
            if (1...3).contains(count) {
                #expect(try Lookup.parse(output).count == count)
            } else {
                #expect(throws: StorageError.self) { try Lookup.parse(output) }
            }
        }
    }

    @Test func automaticRecallReservesRoomForOneFullBatch() {
        #expect(LookupLimits.prefetchReads == 3)
        #expect(LookupLimits.prefetchReads + LookupLimits.batchSize.upperBound == 6)
        #expect(!LookupLimits.permitsCall(after: -1))
        #expect(!LookupLimits.permitsRead(after: -1))
        let now = ContinuousClock.now
        let end = now + LookupLimits.attemptDuration
        #expect(end == now + .seconds(35))
        let loop = AgentLoop()
        for calls in 0...3 {
            for reads in 0...6 {
                let action = loop.next(eligible: true, consumed: calls, reads: reads, now: now, deadline: end)
                let expected: AgentLoop.Action = calls < 3 && reads < 6 ? .lookup(until: now + .seconds(12)) : .answer
                #expect(action == expected)
            }
        }
    }

    @Test func budgetReservesTheOutputLimitUsedAtDispatch() {
        for window in [1024, 8192, 32768] {
            let model = ModelProfile(name: "Fixture", kind: .openAI, endpoint: "", model: "fixture", contextLength: window)
            for purpose in [ContextPurpose.lookup, .reply] {
                let budget = ContextBudget(model: model, purpose: purpose)
                #expect(budget.limit + min(window / 4, purpose.outputLimit) + min(512, window / 16) == window)
            }
        }
    }
}
