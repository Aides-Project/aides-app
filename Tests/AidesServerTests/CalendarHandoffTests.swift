import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct CalendarHandoffTests {
    func event(day: String = "2040-02-29", time: String = "23:45", zone: String = "Asia/Shanghai") -> CJ {
        .object(["id": .string("real-id"), "version": .int(7), "title": .string("项目例会"),
                 "date": .string(day), "time": .string(time), "timeZone": .string(zone)])
    }

    @Test func civilDatesAndStableFields() throws {
        let move = try CalendarHandoff(event: event(), revision: 15, minutes: 30)
        #expect(move.schedule == event(day: "2040-03-01", time: "00:15"))
        #expect(move.commit == .object(["revision": .int(15), "records": .array([move.schedule])]))
        #expect(move.preview == "2040-02-29 23:45 → 2040-03-01 00:15 Asia/Shanghai")
        let reverse = try CalendarHandoff(event: move.schedule, revision: 16, minutes: -30)
        #expect(reverse.schedule == event())
    }

    @Test func invalidAndAmbiguousTimesReject() throws {
        for input in [event(time: "", zone: ""), event(day: "2041-02-29"), event(time: "25:00"),
                      event(day: "2026-03-08", time: "01:45", zone: "America/New_York"),
                      event(day: "2026-11-01", time: "01:00", zone: "America/New_York"),
                      event(day: "2026-11-01", time: "00:45", zone: "America/New_York")] {
            #expect(throws: (any Error).self) { try CalendarHandoff(event: input, revision: 1, minutes: 30) }
        }
        for delta in [Int.min, -721, 0, 721, Int.max] {
            #expect(throws: (any Error).self) { try CalendarHandoff(event: event(), revision: 15, minutes: delta) }
        }
    }

    @Test func proposalCannotWidenAuthority() throws {
        let move = try CalendarHandoff(event: event(), revision: 15, minutes: 30)
        try move.check(operation: "list", input: move.lookup)
        try move.check(operation: "schedule", input: move.schedule)
        try move.check(operation: "commit", input: move.commit)
        #expect(throws: ComponentAdapterError.denied) { try move.check(operation: "list", input: .object([:])) }
        #expect(throws: ComponentAdapterError.denied) { try move.check(operation: "delete", input: move.commit) }
        for key in ["title", "time", "date", "timeZone", "id", "version", "extra"] {
            var row = try #require(move.schedule.objectValue)
            row[key] = .string("overridden")
            let changed = CJ.object(["revision": .int(15), "records": .array([.object(row)])])
            #expect(throws: ComponentAdapterError.denied) { try move.check(operation: "commit", input: changed) }
        }
        for input in [CJ.object(["revision": .int(16), "records": .array([move.schedule])]),
                      .object(["revision": .int(15), "records": .array([move.schedule, move.original])])] {
            #expect(throws: ComponentAdapterError.denied) { try move.check(operation: "commit", input: input) }
        }
    }
}
