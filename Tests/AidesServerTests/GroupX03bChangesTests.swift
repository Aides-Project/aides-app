import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX03bChangesTests {
    private static let fixture = GroupX03bDatesTests.calendar("""
    DTSTART:20270312T143000Z
    DTEND:20270312T160000Z
    SEQUENCE:5
    ORGANIZER:mailto:host@example.test
    ATTENDEE;CN="Person: 1";PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:guest@example.test
    ATTENDEE;PARTSTAT=ACCEPTED:mailto:other@example.test
    X-ORIGINAL:yes
    """)

    static func input(_ doc: CalDocument, _ item: CalOccurrence, _ meeting: CalMeeting, series: Bool = false) -> CJ {
        .object(["title":.string(doc.events[item.index].title),"previousStart":.string(item.start),
                 "previousEnd":.string(item.end),"guests":.int(meeting.guests),"scope":.string(series ? "series" : "single"),
                 "notify":.string(meeting.notify),"response":.string("accepted"),
                 "start":.string("2027-03-14T11:15:00-07:00"),"end":.string("2027-03-14T12:15:00-07:00")])
    }

    @Test func editOneAcrossDSTKeepsAlarmsAndOriginalException() throws {
        let doc = try CalDocument(GroupX03bDatesTests.series)
        let window = try GoogleInterval("2027-03-01","2027-04-01")
        let item = try doc.occurrences(in:window)[1]
        let meeting = CalMeeting(doc.events[0],addresses:[],scheduleTag:nil)
        let draft = Self.input(doc,item,meeting)
        let changed = try doc.changing("move",input:draft,item:item,addresses:[],scheduleTag:nil,now:Date())
        #expect(changed.events.count == 3)
        #expect(changed.events[2]["RECURRENCE-ID"]?.value == "20270314T090000")
        #expect(changed.events[2]["X-TEAM"]?.value == "hello世界")
        #expect(changed.events[2].alarms.map(\.raw) == doc.events[0].alarms.map(\.raw))
        #expect(changed.events[1].lines.map(\.raw) == doc.events[1].lines.map(\.raw))
        #expect(try changed.occurrences(in:window).map(\.start) == ["2027-03-07T09:00:00-08:00","2027-03-14T11:15:00-07:00","2027-03-29T12:00:00-07:00"])
        let cancelled = try doc.changing("cancel",input:draft,item:item,addresses:[],scheduleTag:nil,now:Date())
        #expect(try cancelled.occurrences(in:window).count == 2)
        let series = Self.input(doc,item,meeting,series:true)
        let all = try doc.changing("cancel",input:series,item:item,addresses:[],scheduleTag:nil,now:Date())
        #expect(try all.occurrences(in:window).isEmpty)
        #expect(throws:ComponentAdapterError.self) {
            try doc.changing("move",input:series,item:item,addresses:[],scheduleTag:nil,now:Date())
        }
    }

    @Test func replyOnlyAsVerifiedGuest() throws {
        let doc = try CalDocument(Self.fixture)
        let item = try doc.occurrences(in:GoogleInterval("2027-03-11","2027-03-15"))[0]
        let addresses: Set<String> = ["guest@example.test"]
        let tag = "\"schedule\""
        let guest = CalMeeting(doc.events[0],addresses:addresses,scheduleTag:tag)
        #expect(guest.role == "attendee" && guest.notify == "host@example.test")
        let draft = Self.input(doc,item,guest)
        let changed = try doc.changing("reply",input:draft,item:item,addresses:addresses,scheduleTag:tag,now:Date())
        let attendees = changed.events[0].all("ATTENDEE")
        #expect(attendees[0].params["PARTSTAT"] == "ACCEPTED")
        #expect(attendees[0].params["CN"] == "\"Person: 1\"")
        #expect(attendees[1].raw == doc.events[0].all("ATTENDEE")[1].raw)
        #expect(changed.events[0]["SEQUENCE"]?.value == "5")
        let rejected: [(Set<String>,String?)] = [(addresses,nil),([],tag),(["host@example.test"],tag),
                            (["guest@example.test","other@example.test"],tag)]
        for (who, proof) in rejected {
            #expect(throws:ComponentAdapterError.self) {
                try doc.changing("reply",input:draft,item:item,addresses:who,scheduleTag:proof,now:Date())
            }
        }
        #expect(throws:ComponentAdapterError.self) {
            try doc.changing("cancel",input:draft,item:item,addresses:addresses,scheduleTag:tag,now:Date())
        }
        #expect(throws:ComponentAdapterError.self) {
            try changed.changing("reply",input:draft,item:item,addresses:addresses,scheduleTag:tag,now:Date())
        }
    }

    @Test func createEscapesTextAndFoldsWithoutSplittingUnicode() throws {
        let title = String(repeating:"安排，;\\", count:25)
        let data: CJ = .object(["title":.string(title),"start":.string("2027-03-13"),"end":.string("2027-03-15")])
        let doc = try CalDocument.create(data,uid:UUID(),now:Date())
        #expect(try CalDocument(doc.text).events[0].title == title)
        #expect(doc.text.components(separatedBy:"\r\n").allSatisfy { $0.utf8.count <= 75 })
        #expect(throws:ComponentAdapterError.self) {
            try CalDocument.create(.object(["title":.string("Fake\nATTENDEE:mailto:evil@example.test"),
                "start":.string("2027-03-13"),"end":.string("2027-03-15")]),uid:UUID(),now:Date())
        }
    }
}

extension GroupX03bChangesTests {
    @Test func previewShowsTargetsAndRejectsHiddenMail() throws {
        let doc = try CalDocument(Self.fixture)
        let item = try doc.occurrences(in:GoogleInterval("2027-03-11","2027-03-15"))[0]
        let meeting = CalMeeting(doc.events[0],addresses:["host@example.test"],scheduleTag:"\"tag\"")
        var draft = try #require(Self.input(doc,item,meeting).objectValue)
        draft["version"] = .string(String(repeating:"a",count:64))
        draft["id"] = .string(String(repeating:"b",count:64))
        func preview(_ data: CJ) throws -> String {
            try GroupX03b.preview("move",input:data,account:"work",calendar:"personal",endpoint:"https://cloud.example")
        }
        let summary = try preview(.object(draft))
        #expect(summary.contains("guest@example.test, other@example.test"))
        #expect(summary.contains(item.start))
        #expect(summary.contains("单次日程"))
        draft["notify"] = .string("unknown")
        #expect(throws:ComponentAdapterError.self) { try preview(.object(draft)) }
        let alarm = try CalDocument(Self.fixture.replacingOccurrences(of:"END:VEVENT",with:"BEGIN:VALARM\nACTION:EMAIL\nEND:VALARM\nEND:VEVENT"))
        #expect(CalMeeting(alarm.events[0],addresses:["host@example.test"],scheduleTag:"\"tag\"").role == "reader")
        #expect(try !doc.matches(alarm))
    }
}
