import AidesCore
import Testing
@testable import AidesServer

struct EcoE01aWidgetTests {
    @Test func preservesWallTimeAndOffsetOnBothSidesOfClockChanges() throws {
        let spring = try CalendarWidgetInterval.summary("2027-03-14T01:15:00-08:00","2027-03-14T03:15:00-07:00",allDay:false)
        #expect(spring == "2027-03-14\n01:15 UTC−08\n→ 03:15 UTC−07")
        let autumn = try CalendarWidgetInterval.summary("2027-11-07T01:15:00-07:00","2027-11-07T01:15:00-08:00",allDay:false)
        #expect(autumn == "2027-11-07\n01:15 UTC−07\n→ 01:15 UTC−08")
        let flight = try CalendarWidgetInterval.summary("2027-07-15T09:00:00+05:45","2027-07-15T10:10:00+02:00",allDay:false)
        #expect(flight == "2027-07-15\n09:00 UTC+05:45\n→ 10:10 UTC+02")
    }

    @Test func secondsFractionAndYearBoundary() throws {
        let exact = try CalendarWidgetInterval.summary("2027-03-14T09:15:02.123456789Z","2027-03-14T10:15:07Z",allDay:false)
        #expect(exact == "2027-03-14\n09:15:02.123456789–10:15:07 UTC")
        let year = try CalendarWidgetInterval.summary("2027-12-31T23:59:00Z","2028-01-01T01:00:00Z",allDay:false)
        #expect(year == "UTC\n2027-12-31 23:59\n→ 2028-01-01 01:00")
        let crossing = try CalendarWidgetInterval.summary("2027-12-31T23:30:00+02:00","2028-01-01T00:15:00+01:00",allDay:false)
        #expect(crossing == "2027 → 2028\n12-31 23:30 +02:00\n01-01 00:15 +01:00")
    }

    @Test func allDayShowsOccupiedCivilDatesOnly() throws {
        #expect(try CalendarWidgetInterval.summary("2027-03-14","2027-03-15",allDay:true) == "2027-03-14")
        #expect(try CalendarWidgetInterval.summary("2028-02-28","2028-03-01",allDay:true) == "2028-02-28\n→ 2028-02-29")
        #expect(try CalendarWidgetInterval.summary("2027-12-31","2028-01-02",allDay:true) == "2027-12-31\n→ 2028-01-01")
    }

    @Test func widgetOnlyAndOnlyWithOptInSchema() throws {
        let fields = CJ.object(["interval":.object(["type":.string("string")])])
        let rows = CJ.object(["items":.object(["properties":fields])])
        let output = CJ.object(["properties":.object(["items":rows])])
        let op = CJ.object(["id":.string("events"),"output":output])
        var row: [String:CJ] = ["start":.string("2027-03-14T09:15:00Z"),"end":.string("2027-03-14T10:15:00Z"),
                                "allDay":.bool(false),"timeZone":.string("Pacific Standard Time")]
        let result = CJ.object(["items":.array([.object(row)]),"next":.int(20)])
        for caller in ["view","agent","automation"] {
            #expect(try CalendarWidgetInterval.project(result,caller:caller,operation:op) == result)
        }
        let old = CJ.object(["id":.string("events")])
        #expect(try CalendarWidgetInterval.project(result,caller:"widget",operation:old) == result)
        let projected = try CalendarWidgetInterval.project(result,caller:"widget",operation:op)
        row["interval"] = .string("2027-03-14\n09:15–10:15 UTC")
        #expect(projected == .object(["items":.array([.object(row)]),"next":.int(20)]))
    }
}
