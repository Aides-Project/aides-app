import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN15dCalendarTests {
    let binding = UUID()

    func departure(_ start: String = "2027-02-11T13:30:00+09:00", zone: String = "Asia/Tokyo",
                   status: String = "confirmed", version: Int = 1) -> TravelEvent? {
        TravelEvent(item: .object(["id":.string("4F506E4B-9574-4654-9534-794F6E67561B"), "version":.int(version),
                  "title":.string("Private title"),"code":.string("Private code"),"source":.string("Email"),
                  "status":.string(status),"kind":.string("booking"),"start":.string(start),"zone":.string(zone)]),
            connector: binding)
    }

    @Test func explicitCommandOnly() throws {
        let event = try #require(departure())
        let changed = try #require(departure(version: 2))
        #expect(event.eventID == changed.eventID)
        #expect(event.reference != changed.reference)
        #expect(event.record["id"] == .string(event.eventID))
        #expect(event.record["title"] == .string("Travel"))
        #expect(event.record.objectValue?.count == 5)
        let proposal = CalendarHandoff(departure: event, revision: 2)
        try proposal.check(operation: "commit", input: proposal.commit)
        #expect(throws: (any Error).self) { try proposal.check(operation: "schedule", input: proposal.schedule) }
        #expect(throws: (any Error).self) { try proposal.check(operation: "list", input: proposal.lookup) }
        #expect(throws: (any Error).self) {
            try proposal.check(operation: "commit", input: CalendarHandoff(departure: event, revision: 3).commit)
        }
        let action = AreaHandoffAction.addTravelEvent(reference: event.reference)
        let data = try JSONEncoder().encode(action)
        #expect(!String(decoding: data, as: UTF8.self).contains("Private"))
        #expect(try JSONDecoder().decode(AreaHandoffAction.self, from: data) == action)
        #expect(action != .addTravelEvent(reference: changed.reference))
    }

    @Test func refusesUnknownTimes() {
        #expect(departure(status: "cancelled") == nil)
        #expect(departure(status: "planned") == nil)
        #expect(departure(zone: "") == nil)
        #expect(departure("2027-02-11T13:30:00-09:00") == nil)
        #expect(departure("2027-11-07T01:30:00-04:00", zone: "America/New_York") == nil)
        #expect(departure("2027-03-14T02:30:00-05:00", zone: "America/New_York") == nil)
    }
}
