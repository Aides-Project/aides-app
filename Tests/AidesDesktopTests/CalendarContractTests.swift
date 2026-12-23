import Foundation
import Testing
import AidesCore
@testable import AidesDesktop

struct SyntheticCalendarBinding {
    let workspace = UUID(), area = UUID(), binding = UUID(), target = UUID(), installation = UUID()
    var generation = UUID()
    let calendar = EventCalendar(sourceID: "private-source", calendarID: "private-calendar",
                                 source: "Example", title: "Team", writable: true)

    func call(_ operation: String, _ fields: [String: ComponentJSON], resource: String = "",
              approved: Bool = true) -> AppleInvocation {
        let write = ["create", "update", "delete"].contains(operation)
        return AppleInvocation(workspace: workspace, origin: UUID(), host: nil,
            approver: write && approved ? UUID() : nil, target: target, area: area, project: nil,
            component: "example", installation: installation, binding: binding, generation: generation,
            resource: resource, profile: "apple.calendar", operation: operation, input: .object(fields),
            mutation: write, authorization: operation == "selectSource")
    }

    var create: [String: ComponentJSON] {
        ["title": .string("Meeting"), "start": .string("2026-03-08T01:30:00-08:00"),
         "end": .string("2026-03-08T03:30:00-07:00"), "allDay": .bool(false),
         "timeZone": .string("America/Los_Angeles")]
    }
}

struct CalendarContractTests {
    let fixture = SyntheticCalendarBinding()

    @Test func grantBindsIdentityAndActions() throws {
        let source = fixture.calendar
        let call = fixture.call("selectSource", [:])
        let grant = source.reference(call, actions: ["list", "get"])
        #expect(try EventCalendar.actions(grant) == ["list", "get"])
        #expect(!grant.contains("private"))
        #expect(source.reference(fixture.call("list", [:]), actions: ["list", "get"]) == grant)
        #expect(source.reference(call, actions: ["list"]) != grant)
        var rebound = fixture
        rebound.generation = UUID()
        #expect(source.reference(rebound.call("list", [:]), actions: ["list", "get"]) != grant)
        let rename = EventCalendar(sourceID: source.sourceID, calendarID: source.calendarID,
                                   source: source.source, title: "Renamed", writable: true)
        #expect(rename.reference(call, actions: ["list", "get"]) != grant)
    }

    @Test func explicitDST() throws {
        let request = try EventRequest(fixture.call("create", fixture.create))
        guard case .create(let edit) = request, let schedule = edit.schedule else { throw AppleFailure.invalid }
        #expect(schedule.end.timeIntervalSince(schedule.start) == 3600)
        let zone = schedule.zone
        for bad in ["2026-02-30T01:30:00Z", "2026-03-08T02:30:00-08:00", "2026-03-08T02:30:00-07:00",
                    "2026-03-08T01:30:00", "2026-02-15T01:30:00+16:00"] {
            #expect(throws: AppleFailure.invalid) { try EventSchedule.instant(bad, zone: zone) }
        }
        let first = try EventSchedule.instant("2026-11-01T01:30:00-07:00", zone: zone)
        let second = try EventSchedule.instant("2026-11-01T01:30:00-08:00", zone: zone)
        #expect(second.timeIntervalSince(first) == 3600)
    }

    @Test func allDayIsCivil() throws {
        var fields = fixture.create
        fields["start"] = .string("2026-03-08T00:00:00-08:00")
        fields["end"] = .string("2026-03-09T00:00:00-07:00")
        fields["allDay"] = .bool(true)
        fields["frequency"] = .string("daily")
        fields["count"] = .number(4)
        let request = try EventRequest(fixture.call("create", fields))
        guard case .create(let edit) = request, let schedule = edit.schedule else { throw AppleFailure.invalid }
        #expect(schedule.end.timeIntervalSince(schedule.start) == 23 * 3600)
        let converted = try schedule.floating(in: .gmt)
        #expect(EventSchedule.timestamp(converted.start) == "2026-03-08T00:00:00Z")
        #expect(converted.end.timeIntervalSince(converted.start) == 86400)
    }

    @Test func closedFieldsAndApproval() throws {
        let invalid: [String: ComponentJSON] = ["attendees": .array([]), "calendar": .string("injected"),
            "alarmMinutes": .number(1.2), "frequency": .string("daily"), "count": .number(5),
            "notes": .string(String(repeating: "中", count: 3000)), "location": .number(2),
            "title": .string(" "), "timeZone": .string("Bad"), "allDay": .bool(true)]
        for (key, value) in invalid {
            var fields = fixture.create
            fields[key] = value
            #expect(throws: AppleFailure.invalid) { try EventRequest(fixture.call("create", fields)) }
        }
        #expect(throws: AppleFailure.invalid) { try EventRequest(fixture.call("create", fixture.create, approved: false)) }
        #expect(throws: AppleFailure.invalid) { try EventRequest(fixture.call("delete", [:])) }
    }

    @Test func boundedQuery() throws {
        let blank: [String: ComponentJSON] = ["start": .string(""), "end": .string("")]
        guard case .empty = try EventRequest(fixture.call("list", blank)) else { throw AppleFailure.invalid }
        var fields: [String: ComponentJSON] = ["start": .string("2026-05-01"), "end": .string("2026-05-03")]
        guard case .list = try EventRequest(fixture.call("list", fields)) else { throw AppleFailure.invalid }
        fields["limit"] = .number(51)
        #expect(throws: AppleFailure.invalid) { try EventRequest(fixture.call("list", fields)) }
        fields["limit"] = nil
        fields["end"] = .string("2029-01-01")
        #expect(throws: AppleFailure.invalid) { try EventRequest(fixture.call("list", fields)) }
    }
}
