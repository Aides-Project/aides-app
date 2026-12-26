import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoE01aEventTests {
    @Test func daylightAndCivilDays() throws {
        let span = try GoogleInterval("2027-03-14T01:15:00-08:00","2027-03-14T03:15:00-07:00")
        #expect(span.until.timeIntervalSince(span.from) == 3600)
        let day = try GoogleInterval("2027-03-14","2027-03-15")
        #expect(day.day)
        #expect(try day.payload(zone:"")["end"] == .object(["date":.string("2027-03-15")]))
        for invalid in ["2027-02-29","2027-03-15","2027-03-14T00:00:00","2027-03-14T00:00:00Z"] {
            #expect(throws:ComponentAdapterError.invalid) { try GoogleInterval(invalid,"2027-03-15") }
        }
    }
    @Test func rolesAndVersionPins() throws {
        var raw: [String:CJ] = ["id":.string("item1"),"summary":.string("Budget"),
            "status":.string("confirmed"),"organizer":.object(["self":.bool(true)]),"etag":.string("\"123\""),
            "recurrence":.array([.string("RRULE:FREQ=DAILY")]),
            "start":.object(["date":.string("2027-01-01")]),"end":.object(["date":.string("2027-01-02")])]
        let event = try GoogleCalendarEvent(.object(raw), resource:"one@example.test", agent:false)
        #expect(event.master && event.series == event.id)
        let second = try GoogleCalendarEvent(.object(raw), resource:"two@example.test", agent:false)
        #expect(event.version != second.version)
        var proposal = event.row.objectValue ?? [:]
        proposal["previousStart"] = proposal["start"]
        proposal["previousEnd"] = proposal["end"]
        proposal["notify"] = .string("all")
        proposal["scope"] = .string("series")
        try event.check(.object(proposal),reply:false)
        proposal["scope"] = .string("single")
        #expect(throws: ComponentAdapterError.conflict) { try event.check(.object(proposal),reply:false) }
        raw["attendeesOmitted"] = .bool(true)
        let locked = try GoogleCalendarEvent(.object(raw),resource:event.resource,agent:false)
        #expect(throws: ComponentAdapterError.denied) { try locked.check(.object(proposal),reply:false) }
    }
}
