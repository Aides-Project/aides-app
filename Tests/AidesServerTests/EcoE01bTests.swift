import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoE01bTests {
    static func event(_ fields: [String:CJ] = [:]) -> CJ {
        let base: [String:CJ] = [
            "id":.string("occ-2"),"changeKey":.string("v1+A="),"isCancelled":.bool(false),
            "type":.string("exception"),"seriesMasterId":.string("series1"),"isAllDay":.bool(false),
            "start":.object(["dateTime":.string("2027-03-14T09:15:00.0000000"),"timeZone":.string("UTC")]),
            "end":.object(["dateTime":.string("2027-03-14T10:15:00.0000000"),"timeZone":.string("UTC")]),
            "originalStartTimeZone":.string("Pacific Standard Time"),"subject":.string("Review"),
            "responseStatus":.object(["response":.string("organizer")]),"isOrganizer":.bool(true),
            "showAs":.string("busy"),"attendees":.array([.object(["name":.string("Private")])]),
            "body":.string("Never return this")
        ]
        return .object(base.merging(fields) { _,value in value })
    }
    static func parsed(_ fields: [String:CJ] = [:], write: Bool = true, binding: String = "A") throws -> OutlookEvent {
        try OutlookEvent(event(fields),resource:"cal1",writable:write,binding:binding)
    }

    @Test func offsetInstantsAndExclusiveCivilDates() throws {
        let span = try OutlookInterval("2027-03-14T01:15:00-08:00","2027-03-14T03:15:00-07:00")
        #expect(span.end.timeIntervalSince(span.start) == 3600)
        #expect(span.first == "2027-03-14T09:15:00Z")
        let day = try OutlookInterval("2028-02-29","2028-03-01")
        #expect(day.civil && day.last == "2028-03-01")
        for start in ["2027-02-29","2027-02-31","2027-03-01","2027-03-01T08:00:00","2026-01-01"] {
            #expect(throws: ComponentAdapterError.invalid) { try OutlookInterval(start,"2027-03-01") }
        }
        let all = try Self.parsed(["isAllDay":.bool(true),
            "start":.object(["dateTime":.string("2027-03-14T00:00:00"),"timeZone":.string("UTC")]),
            "end":.object(["dateTime":.string("2027-03-15T00:00:00"),"timeZone":.string("UTC")])])
        #expect(all.row["end"] == .string("2027-03-15"))
        #expect(try !all.overlaps(OutlookInterval("2027-03-15","2027-03-16")))
    }

    @Test func restrictScopeIdentityAndProjection() throws {
        let item = try Self.parsed()
        #expect(item.row["series"] == .string("series1"))
        #expect(item.row["scope"] == .string("single"))
        #expect(item.row["guests"] == .int(1))
        #expect(item.row["body"] == nil && item.row["attendees"] == nil)
        #expect(try Self.parsed(binding:"B").row["version"] != item.row["version"])
        #expect(try Self.parsed(write:false).row["role"] == .string("reader"))
        #expect(try Self.parsed(["isCancelled":.bool(true)]).row["organizer"] == .bool(false))
        #expect(throws: ComponentAdapterError.invalid) { try Self.parsed(["id":.string("../me")]) }
        #expect(throws: ComponentAdapterError.invalid) { try Self.parsed(["seriesMasterId":.string("occ-2")]) }
    }
}
