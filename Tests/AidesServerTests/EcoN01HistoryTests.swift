import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor HistoryServer {
    let sensor = "sensor.study"
    let scenario: String
    var pages = 0, probes = 0
    let attributes = CJ.object(["device_class":.string("temperature"),"unit_of_measurement":.string("°C")])

    init(_ scenario:String) { self.scenario = scenario }

    func serve(_ path: [String], _ query:[URLQueryItem]) throws -> (Int,CJ) {
        if path == ["api","states",sensor] {
            #expect(query.isEmpty)
            probes += 1
            if scenario == "removed" { return (404,.null) }
            if scenario == "revoked" && probes > 1 { throw ComponentAdapterError.denied }
            return (200,.object(["entity_id":.string(sensor),"attributes":attributes]))
        }
        #expect(path.count == 4)
        #expect(path.prefix(3) == ["api","history","period"])
        #expect(query.first == URLQueryItem(name:"filter_entity_id",value:sensor))
        #expect(query.map(\.name) == ["filter_entity_id","end_time","significant_changes_only"])
        let start = try HomeHistory.date(.string(path[3]))
        let end = try HomeHistory.date(.string(query[1].value ?? ""))
        #expect(end > start && end.timeIntervalSince(start) <= 21600)
        pages += 1
        if scenario == "disabled" { return (404,.null) }
        if scenario == "empty" { return (200,.array([])) }
        if scenario == "segmented" && pages == 1 { throw ComponentAdapterError.limit }
        let id = scenario == "other" ? "sensor.other" : sensor
        let value = scenario == "unknown" ? "unavailable" : "23.5"
        let row = CJ.object(["entity_id":.string(id),"state":.string(value),"last_updated":.string(path[3]),
                             "attributes":attributes])
        return (200,.array([.array([row,row])]))
    }

    nonisolated func api() -> HomeHistory {
        HomeHistory(sensor:sensor,instance:"Home") { try await self.serve($0,$1) }
    }
}

struct EcoN01HistoryTests {
    @Test func fullTimestampRequired() throws {
        let utc = try HomeHistory.date(.string("2026-09-01T08:00:00.123456+00:00"))
        #expect(try HomeHistory.date(.string("2026-09-01T10:00:00.123456+02:00")) == utc)
        for invalid in ["08:00:00.123","2026-09-01T08:00:00Zextra","2026-09-01T08:00:00"] {
            #expect(throws: ComponentAdapterError.invalid) { try HomeHistory.date(.string(invalid)) }
        }
    }

    @Test func separateGrantAndBoundedHistory() async throws {
        let server = HistoryServer("segmented")
        let result = try await server.api().trend(hours:"24")
        #expect(await server.pages == 9)
        #expect(await server.probes == 2)
        #expect(result["status"] == .string("gaps"))
        let rows = try #require(result["items"]?.arrayValue)
        #expect(rows.count == 24)
        #expect(rows[0]["value"] == .number(23.5))
        #expect(rows[0]["unit"] == .string("°C"))
        #expect(rows[1]["value"] == nil)
        await #expect(throws: ComponentAdapterError.denied) { try await server.api().trend(hours:"300") }
    }

    @Test func unavailableHistoryAndRevocation() async throws {
        for status in ["removed","disabled","empty"] {
            let value = try await HistoryServer(status).api().trend(hours:"1")
            #expect(value["items"] == .array([]))
            #expect(value["status"] == .string(status))
        }
        for scenario in ["other","revoked"] {
            await #expect(throws: ComponentAdapterError.denied) { try await HistoryServer(scenario).api().trend(hours:"1") }
        }
        let unknown = try await HistoryServer("unknown").api().trend(hours:"1")
        #expect(unknown["items"]?.arrayValue?.allSatisfy({ $0["value"] == nil }) == true)
    }
}
