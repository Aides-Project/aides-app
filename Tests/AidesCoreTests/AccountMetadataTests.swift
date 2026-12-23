import Foundation
import Testing
@testable import AidesCore

struct AccountMetadataTests {
    @Test func civilDates() throws {
        for invalid in ["", "0000-01-01", "2023-02-29", "2024-04-31", "2024-01-32", "2026-1-02", "2026-00-01",
                        "２０２６-01-01", "2026-01-01T00:00Z", "2026-01-01\n"] {
            #expect(AccountExpiryDay(invalid) == nil)
        }
        for value in ["2024-02-29", "2028-01-01", "9999-12-31"] {
            let date = try #require(AccountExpiryDay(value))
            #expect(AccountExpiryDay.day(date.pickerDate, in: .gmt) == value)
        }
    }

    @Test func receiverTimeZoneAndDaylightSaving() throws {
        let day = try #require(AccountExpiryDay("2026-03-14"))
        let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let sydney = try #require(TimeZone(identifier: "Australia/Sydney"))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-03-07T07:59:59Z"))
        #expect(!day.reminderDue(now: now, in: losAngeles))
        #expect(day.reminderDue(now: now, in: sydney))
        #expect(day.daysRemaining(now: now + 1, in: losAngeles) == 7)
        #expect(day.reminderDue(now: now + 1, in: losAngeles))
        #expect(day.daysRemaining(now: now + 7 * 86400, in: losAngeles) == 0)
        #expect(!day.reminderDue(now: now + 8 * 86400, in: losAngeles))
    }

    @Test func displayName() {
        for invalid in [" ", "a\nb", "a\u{202E}test", "\u{200B}", String(repeating: "a", count: 121)] {
            #expect(AccountDisplayName.validated(invalid) == nil)
        }
        #expect(AccountDisplayName.validated("  悉尼大学 🎓  ") == "悉尼大学 🎓")
    }
}
