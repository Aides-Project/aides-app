import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct LookupLimitsTests {
    @Test func parserUsesTheCurrentFrameAndPreservesLegacyAdmission() throws {
        #expect(!Lookup.rules.contains("1 to 3 reads"))
        #expect(Lookup.rules.contains("one proposal for approval"))
        for count in [0, 1, 2, 3, 4, 8, 180] {
            let entries = Array(repeating: #"{"op":"list_resources"}"#, count: count).joined(separator: ",")
            let output = #"{"requests":[\#(entries)]}"#
            if count > 0 {
                #expect(try Lookup.parse(output).count == count)
            } else {
                #expect(throws: StorageError.self) { try Lookup.parse(output) }
            }
            if (1...3).contains(count) {
                #expect(try Lookup.parse(output, continuing: false).count == count)
            } else {
                #expect(throws: StorageError.self) { try Lookup.parse(output, continuing: false) }
            }
        }
    }

    @Test func batchSizeDoesNotLimitTheRunningTotal() {
        #expect(LookupLimits.batchSize == 1...3)
        #expect(!LookupLimits.permitsCall(after: -1))
        #expect(!LookupLimits.permitsRead(after: -1))
        #expect(!LookupLimits.permitsCall(after: .max))
        #expect(!LookupLimits.permitsRead(after: .max))
        let now = ContinuousClock.now
        let end = now + .seconds(35)
        let loop = AgentLoop()
        for calls in [0, 1, 2, 3, 4, 24, 25, 1024] {
            for reads in [0, 1, 5, 6, 7, 18, 19, 3072] {
                let action = loop.next(eligible: true, consumed: calls, reads: reads, now: now, deadline: end)
                #expect(action == .lookup(until: now + .seconds(12)))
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
