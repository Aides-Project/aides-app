import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX03bDatesTests {
    static func calendar(_ content: String) -> String {
        """
        BEGIN:VCALENDAR
        VERSION:2.0
        PRODID:-//test//EN
        BEGIN:VEVENT
        UID:week
        DTSTAMP:20270102T000000Z
        SUMMARY:Review
        \(content)
        END:VEVENT
        END:VCALENDAR
        """
    }

    static let series = calendar("""
    DTSTART;TZID=America/Los_Angeles:20270307T090000
    DTEND;TZID=America/Los_Angeles:20270307T100000
    RRULE:FREQ=WEEKLY;COUNT=5;BYDAY=SU
    EXDATE;TZID=America/Los_Angeles:20270321T090000
    X-TEAM:hello
     世界
    BEGIN:VALARM
    ACTION:DISPLAY
    TRIGGER:-PT15M
    DESCRIPTION:Reminder
    END:VALARM
    END:VEVENT
    BEGIN:VEVENT
    UID:week
    RECURRENCE-ID;TZID=America/Los_Angeles:20270328T090000
    SUMMARY:Moved
    DTSTART;TZID=America/Los_Angeles:20270329T120000
    DTEND;TZID=America/Los_Angeles:20270329T130000
    """)

    @Test func dstAndExceptions() throws {
        let document = try CalDocument(Self.series)
        let window = try GoogleInterval("2027-03-01","2027-04-01")
        let occurrences = try document.occurrences(in:window)
        #expect(occurrences.map(\.start) == ["2027-03-07T09:00:00-08:00","2027-03-14T09:00:00-07:00","2027-03-29T12:00:00-07:00"])
        #expect(document.events[0]["X-TEAM"]?.value == "hello世界")
        #expect(try CalDocument(document.text).text == document.text)
        #expect(try document.occurrences(in:GoogleInterval("2027-04-05","2027-04-12")).isEmpty)
    }

    @Test func dayDurationsFollowEachRecurrenceButClockUnitsAndDTENDAreExact() throws {
        for (start, end, month, nominal, elapsed) in [
            ("20270306","20270307","03","2027-03-14T09:00:00-07:00","2027-03-14T10:00:00-07:00"),
            ("20271030","20271031","11","2027-11-07T09:00:00-08:00","2027-11-07T08:00:00-08:00")
        ] {
            for (property, result) in [("DURATION:P1D",nominal),("DURATION:PT24H",elapsed),
                                       ("DTEND;TZID=America/Los_Angeles:\(end)T090000",elapsed)] {
                let doc = try CalDocument(Self.calendar("""
                DTSTART;TZID=America/Los_Angeles:\(start)T090000
                \(property)
                RRULE:FREQ=WEEKLY;COUNT=2
                """))
                let window = try GoogleInterval("2027-\(month)-01","2027-\(month)-19")
                #expect(try doc.occurrences(in:window).last?.end == result)
            }
        }
    }

    @Test func longerLocalDaysOverlappingTheWindowAndClockSuffixes() throws {
        let window = try GoogleInterval("2027-11-07T16:30:00Z","2027-11-07T17:00:00Z")
        for rule in ["RRULE:FREQ=WEEKLY","RDATE;TZID=America/Los_Angeles:20271106T090000"] {
            let doc = try CalDocument(Self.calendar("""
            DTSTART;TZID=America/Los_Angeles:20271030T090000
            DURATION:P1D
            \(rule)
            """))
            let events = try doc.occurrences(in:window)
            #expect(events.map(\.end) == ["2027-11-07T09:00:00-08:00"])
        }
        let doc = try CalDocument(Self.calendar("""
        DTSTART;TZID=America/Los_Angeles:20271106T013000
        DURATION:P1DT1H
        """))
        let events = try doc.occurrences(in:GoogleInterval("2027-11-06","2027-11-08"))
        #expect(events.first?.end == "2027-11-07T01:30:00-08:00")
    }

    @Test func repeatedHourStartsAtFirstInstantAndMayEndAtSecond() throws {
        let window = try GoogleInterval("2027-11-07","2027-11-08")
        for start in ["20271107","20271031"] {
            let doc = try CalDocument(Self.calendar("""
            DTSTART;TZID=America/Los_Angeles:\(start)T013000
            DURATION:PT1H
            RRULE:FREQ=WEEKLY;COUNT=2
            """))
            let events = try doc.occurrences(in:window)
            #expect(events.map(\.start) == ["2027-11-07T01:30:00-07:00"])
            #expect(events.map(\.end) == ["2027-11-07T01:30:00-08:00"])
        }
        let missing = try CalStamp(CalLine("DTSTART;TZID=America/Los_Angeles:20270314T023000"))
        #expect(missing.display(missing.date) == "2027-03-14T03:30:00-07:00")
    }

    @Test func calendarWeeksRetainTheLocalHour() throws {
        let doc = try CalDocument(Self.calendar("""
        DTSTART;TZID=America/Los_Angeles:20270307T090000
        DURATION:P1W
        """))
        let events = try doc.occurrences(in:GoogleInterval("2027-03-07","2027-03-15"))
        #expect(events.first?.end == "2027-03-14T09:00:00-07:00")
    }

    @Test func exclusiveDatesAndMissingEnd() throws {
        let text = Self.calendar("DTSTART;VALUE=DATE:20270313\nDTEND;VALUE=DATE:20270315")
        let document = try CalDocument(text)
        let items = try document.occurrences(in:GoogleInterval("2027-03-14","2027-03-15"))
        #expect(items.first?.end == "2027-03-15")
        #expect(try document.occurrences(in:GoogleInterval("2027-03-15","2027-03-16")).isEmpty)
        let day = try CalDocument(Self.calendar("DTSTART;VALUE=DATE:20280229"))
        #expect(try day.occurrences(in:GoogleInterval("2028-02-20","2028-03-02")).first?.end == "2028-03-01")
    }

    @Test func invalidAndAmbiguousObjectsCannotBeRewritten() throws {
        for raw in ["UID:again","DTSTART:20270229T010000Z","DTSTART:20270310T040000",
                    "DTSTART:20270310T010000Z\nRRULE:FREQ=WEEKLY;COUNT=0",
                    "DTSTART:20270310T010000Z\nRRULE:FREQ=DAILY;COUNT=4;INTERVAL=-2",
                    "DTSTART:20270310T010000Z\nBEGIN:VALARM"] {
            #expect(throws:ComponentAdapterError.self) {
                _ = try CalDocument(Self.calendar(raw)).occurrences(in:GoogleInterval("2027-03-01","2027-04-01"))
            }
        }
    }
}
