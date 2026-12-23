import AidesCore
import EventKit
import Foundation
import Testing
@testable import AidesDesktop

/// Real EventKit value objects only. Never instantiate EKEventStore, call
/// authorizationStatus or fetch a user's calendars from the test process.
struct RemindersEventKitTests {
    @Test func calendarDayAndZonedTimeRoundTrip() throws {
        for due in [SystemReminderDue(), .init(date: "2028-02-29"),
                    .init(date: "2027-02-06", time: "00:00", zone: "UTC"),
                    .init(date: "2027-06-26", time: "10:00", zone: "America/New_York")] {
            let components = try due.components()
            #expect(SystemReminderDue(event: components) == due)
        }
    }

    @Test func recurrenceIntervalsAndComplexRuleProtection() throws {
        for frequency in ["daily", "weekly", "monthly", "yearly"] {
            let original = SystemReminderValues(frequency: frequency, interval: 2)
            let rules = try #require(try original.makeRules())
            var roundTrip = SystemReminderValues()
            let complex = roundTrip.readRules(rules)
            #expect(!complex && original == roundTrip)
        }
        var limited = SystemReminderValues()
        let rule = EKRecurrenceRule(recurrenceWith: .weekly, interval: 1, end: .init(occurrenceCount: 3))
        let complex = limited.readRules([rule])
        #expect(complex)
        #expect(throws: AppleFailure.invalid) { try SystemReminderValues(frequency: "weekly", interval: 0).makeRules() }
    }

    @Test func oneRelativeOrAbsoluteAlarm() throws {
        for original in [SystemReminderValues(minutesBefore: 0), .init(minutesBefore: 15),
                         .init(alarm: Date(timeIntervalSince1970: 1_900_000_000))] {
            let alarms = try #require(original.makeAlarms())
            #expect(alarms.count == 1)
            var result = SystemReminderValues()
            let complex = result.readAlarms(alarms)
            #expect(!complex && original == result)
            let multiple = result.readAlarms(alarms + alarms)
            #expect(multiple)
        }
        var value = SystemReminderValues()
        let uncommon = value.readAlarms([EKAlarm(relativeOffset: -30)])
        #expect(uncommon)
        #expect(value.makeAlarms() == nil)
    }
}
