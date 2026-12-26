import Testing
@testable import AidesServer

struct GroupH05OffsetTests {
    @Test func stableTotalsAndContiguousOffsetsSurviveResume() throws {
        var window = try ServiceOffsetWindow(limit: 10, maxPages: 3)
        #expect(window.offset == 0)
        let more = try window.advance(count: 10, total: 23, nextOffset: 10)
        #expect(more && window.offset == 10)
        var resumed = try ServiceOffsetWindow(limit: 10, maxPages: 3, resuming: window.offset, total: 23)
        for total in [22, 24, nil] {
            #expect(throws: ComponentAdapterError.conflict) { try resumed.advance(count: 10, total: total) }
        }
        for next in [0, 10, 19, 21] {
            #expect(throws: ComponentAdapterError.conflict) {
                try resumed.advance(count: 10, total: 23, nextOffset: next)
            }
        }
        #expect(throws: ComponentAdapterError.conflict) { try resumed.advance(count: 9, total: 23) }
        #expect(resumed.offset == 10)
        let another = try resumed.advance(count: 10, total: 23)
        let last = try resumed.advance(count: 3, total: 23)
        #expect(another && !last && resumed.offset == 23)
        #expect(throws: ComponentAdapterError.invalid) { try resumed.advance(count: 0, total: 23) }
    }

    @Test func unknownTotalsRequireShortFinalPageWithinBudget() throws {
        var window = try ServiceOffsetWindow(limit: 20, maxPages: 2)
        let more = try window.advance(count: 20)
        #expect(more)
        #expect(throws: ComponentAdapterError.invalid) { try window.advance(count: 21) }
        #expect(throws: ComponentAdapterError.limit) { try window.advance(count: 20) }
        #expect(window.offset == 20)
        let last = try window.advance(count: 0)
        #expect(!last && window.offset == 20)
        for offset in [0, 19, 40, Int.max] {
            #expect(throws: ComponentAdapterError.conflict) {
                try ServiceOffsetWindow(limit: 20, maxPages: 2, resuming: offset, total: Int.max)
            }
        }
    }

    @Test func cancelledPageNeverAdvances() async throws {
        let task = Task {
            var window = try ServiceOffsetWindow(limit: 5)
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(throws: CancellationError.self) { try window.advance(count: 5) }
            #expect(window.offset == 0)
        }
        try await task.value
    }
}
