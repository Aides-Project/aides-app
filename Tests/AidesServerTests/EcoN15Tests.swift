import Foundation
import Testing
import AidesCore
@testable import AidesServer

struct EcoN15Tests {
    @Test func offsetMismatchAndDST() throws {
        let early = try EcoN15.instant("2027-11-07T01:30:00-04:00", zone: "America/New_York")
        let late = try EcoN15.instant("2027-11-07T01:30:00-05:00", zone: "America/New_York")
        #expect(late.timeIntervalSince(early) == 3600)
        for (stamp, zone) in [
            ("2027-03-14T02:30:00-05:00", "America/New_York"),
            ("2027-02-01T09:30:00+08:00", "Asia/Tokyo"),
            ("2027-02-29T09:30:00+09:00", "Asia/Tokyo"),
            ("2027-02-01T09:30:00+09:00", "JST"),
            ("2027-02-01T09:30:00+09:00", ""),
            ("2027-02-01T09:30:00", "Asia/Tokyo")
        ] {
            #expect(throws: (any Error).self) { try EcoN15.instant(stamp, zone: zone) }
        }
    }

    private let trip = UUID()
    private var leg: [String:CJ] {
        ["id": .id(UUID()), "title": .string("Flight"), "status": .string("confirmed"),
         "kind": .string("leg"), "trip": .id(trip), "from": .string("Tokyo"), "to": .string("San Francisco"),
         "start": .string("2027-01-08T17:45:00+09:00"), "zone": .string("Asia/Tokyo"),
         "end": .string("2027-01-08T10:00:00-08:00"), "endZone": .string("America/Los_Angeles"),
         "code": .string(""), "source": .string("Manual"), "file": .object([:])]
    }

    @Test func datelineAndLocalStay() throws {
        var row = leg
        try EcoN15.validateItem(.object(row))
        row["end"] = .string("2027-01-08T00:15:00-08:00")
        #expect(throws: ComponentAdapterError.self) { try EcoN15.validateItem(.object(row)) }
        row["kind"] = .string("stay")
        row["zone"] = .string("")
        row["endZone"] = .string("")
        row["start"] = .string("2028-02-28")
        row["end"] = .string("2028-02-29")
        try EcoN15.validateItem(.object(row))
        row["end"] = .string("2028-02-30")
        #expect(throws: (any Error).self) { try EcoN15.validateItem(.object(row)) }
    }

    @Test func itemChangesRequireLiveTripRevisionAndFileGrant() throws {
        let schema = CJ.object(["id": .string("itinerary"), "version": .int(1)])
        let action = CJ.object(["slot": .string("itinerary"), "collection": .string("items"), "action": .string("commit")])
        func validate(_ row: [String:CJ], archived: Bool = false, revision: Int = 1) throws {
            var dataset = ComponentDataset(area: UUID(), name: "Local", definition: schema, revision: 1)
            dataset.records["trips"] = [.object(["id": .id(trip), "archived": .bool(archived)])]
            try EcoN15.validate(.object(["records": .array([.object(row)]), "revision": .int(revision)]),
                              execution: action, dataset: dataset, binding: UUID(), in: ServerState())
        }
        try validate(leg)
        #expect(throws: ComponentAdapterError.self) { try validate(leg, archived: true) }
        #expect(throws: ComponentAdapterError.self) { try validate(leg, revision: 0) }
        var row = leg
        row["kind"] = .string("file")
        for key in ["from","to","start","end","zone","endZone"] { row[key] = .string("") }
        row["file"] = .object(["id": .id(UUID()), "version": .int(1)])
        #expect(throws: ComponentAdapterError.self) { try validate(row) }
    }
}
