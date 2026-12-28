import Foundation
import Testing
@testable import AidesServer

struct RepeatedWallTimeTests {
    @Test func oneSlotPerCivilDayEvenWhenClaimIsLate() throws {
        let format = ISO8601DateFormatter()
        let first = try #require(format.date(from: "2026-04-04T15:30:00Z"))
        for (weekday, expected) in [(nil as Int?, "2026-04-05T16:30:00Z"), (1, "2026-04-11T16:30:00Z")] {
            for drift in [0, 0.001, 30, 1800, 3599] {
                let fire = try AutomationRule.nextTime("02:30", zone: "Australia/Melbourne", weekday: weekday,
                                                       after: first.addingTimeInterval(drift))
                #expect(format.string(from: Date(timeIntervalSince1970: Double(fire))) == expected)
            }
        }
    }

    @Test func strictFirstOccurrenceAndNoInventedHour() throws {
        let format = ISO8601DateFormatter()
        for (clock, from, expected) in [
            ("02:30", "2027-03-14T04:00:00Z", "2027-03-15T06:30:00Z"),
            ("01:30", "2027-11-07T04:00:00Z", "2027-11-07T05:30:00Z"),
            ("01:30", "2027-11-07T05:30:01Z", "2027-11-08T06:30:00Z")
        ] {
            let after = try #require(format.date(from: from))
            let next = try AutomationRule.nextTime(clock, zone: "America/New_York", weekday: nil, after: after)
            #expect(format.string(from: Date(timeIntervalSince1970: Double(next))) == expected)
        }
    }
}
