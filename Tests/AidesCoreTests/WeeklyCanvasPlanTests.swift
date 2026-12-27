import AidesCore
import Foundation
import Testing

struct WeeklyCanvasPlanTests {
    @Test(arguments: [false, true])
    func boundedHostWork(chinese: Bool) throws {
        let plan = try #require(WeeklyCanvasPlan.suggested(weekdayMinutes: 170, saturday: 65, sunday: 45))
        #expect(plan.weekday == 35 && plan.saturday == 60 && plan.sunday == 45 && plan.total == 280)
        let work = plan.document(chinese: chinese, capturedAt: .now)
        #expect(Set(try #require(work.snapshot.input.objectValue).keys) == ["weekday", "saturday", "sunday"])
        let decoded = try CanvasDocument.decode(work.encoded())
        #expect(WeeklyCanvasPlan(document: decoded) == plan)
        #expect(WeeklyCanvasPlan(document: CanvasDocument(work: decoded.work, snapshot: decoded.snapshot, savedState: plan.state)) == nil)
        let change = CanvasEvent(id: "weekday", value: .number(40), sequence: 1)
        let invocation = try decoded.invocation(event: change)
        #expect(invocation.event == change)
        let next = try #require(WeeklyCanvasPlan(weekday: 40, saturday: plan.saturday, sunday: plan.sunday))
        try CanvasFrame(state: next.state).validate(for: decoded.work)
        #expect(WeeklyCanvasPlan(state: next.state)?.total == plan.total + 25)
        #expect(WeeklyCanvasPlan(state: decoded.work.initialState) == plan)
        #expect(throws: CanvasValidationError.self) {
            try decoded.invocation(event: .init(id: "weekday", value: .number(43), sequence: 1))
        }
    }

    @Test func untrustedValuesRejected() throws {
        let before = try #require(WeeklyCanvasPlan.suggested(weekdayMinutes: 140, saturday: 45, sunday: 15))
        let after = try #require(WeeklyCanvasPlan.suggested(weekdayMinutes: 115, saturday: 45, sunday: 15))
        #expect(before.total == 200 && after.total == 175)
        #expect(WeeklyCanvasPlan.suggested(weekdayMinutes: .max, saturday: 0, sunday: 0) == nil)
        #expect(WeeklyCanvasPlan(weekday: 40, saturday: 33, sunday: 10) == nil)
        var invalid = try #require(before.state.objectValue)
        invalid["total"] = .number(999)
        #expect(WeeklyCanvasPlan(state: .object(invalid)) == nil)
        let forged = Data(#"{"weekday":65,"saturday":40,"sunday":45}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(WeeklyCanvasPlan.self, from: forged) }
        #expect(try JSONDecoder().decode(WeeklyCanvasPlan.self, from: JSONEncoder().encode(before)) == before)
    }
}
