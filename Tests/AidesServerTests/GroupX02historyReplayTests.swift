import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Raw responses exercise the wire decoder, including the independent
/// sensor state checks on both sides of each period query.
private actor HistoryReplay {
    let sensor, attributes, value: String
    var probes = 0, periods = 0

    init(_ sensor: String, kind: String, unit: String, value: String) {
        self.sensor = sensor
        self.value = value
        attributes = #"{"device_class":"\#(kind)","unit_of_measurement":"\#(unit)"}"#
    }

    func get(_ path: [String], query: [URLQueryItem]) throws -> (Int, CJ) {
        let body: String
        if path == ["api","states",sensor] {
            #expect(query.isEmpty)
            probes += 1
            body = #"{"entity_id":"\#(sensor)","state":"\#(value)","attributes":\#(attributes)}"#
        } else {
            #expect(path == ["api","history","period","2026-09-01T07:00:00Z"])
            #expect(query == [
                URLQueryItem(name:"filter_entity_id",value:sensor),
                URLQueryItem(name:"end_time",value:"2026-09-01T08:00:00Z"),
                URLQueryItem(name:"significant_changes_only",value:"0")
            ])
            periods += 1
            body = #"""
            [[
              {"entity_id":"\#(sensor)","state":"\#(value)","attributes":\#(attributes),
               "last_updated":"2026-09-01T09:00:01.250000+02:00","last_changed":"2026-09-01T07:00:00Z"},
              {"entity_id":"\#(sensor)","state":"unavailable","last_changed":"2026-09-01T07:03:00Z"},
              {"entity_id":"\#(sensor)","state":"\#(value)","attributes":\#(attributes),
               "last_updated":"2026-09-01T07:04:30Z"}
            ]]
            """#
        }
        return (200, try HomeHistory.decode(Data(body.utf8)))
    }
}

struct GroupX02historyReplayTests {
    @Test func hueAndSmartThingsThroughHomeAssistant() async throws {
        let now = try HomeHistory.date(.string("2026-09-01T08:00:00Z"))
        for (sensor,kind,unit,value) in [
            ("sensor.hue_hall","illuminance","lx","0"),
            ("sensor.hue_room","temperature","°C","19.5"),
            ("sensor.st_air","humidity","%","41"),
            ("sensor.st_room","temperature","°F","70")
        ] {
            let source = HistoryReplay(sensor,kind:kind,unit:unit,value:value)
            let history = HomeHistory(sensor:sensor,instance:"Office") {
                try await source.get($0,query:$1)
            }
            let result = try await history.trend(hours:"1",now:now)
            #expect(await source.probes == 2)
            #expect(await source.periods == 1)
            #expect(result["source"] == .string("Office"))
            #expect(result["sensor"] == .string(sensor))
            #expect(result["status"] == .string("gaps"))
            let rows = try #require(result["items"]?.arrayValue)
            try #require(rows.count == 24)
            let measured = try #require(Double(value))
            #expect(rows[0]["value"] == .number(measured))
            #expect(rows[0]["sample"] == .string("2026-09-01T07:00:01Z"))
            #expect(rows[0]["unit"] == .string(unit))
            #expect(rows[1]["sample"] == .string("2026-09-01T07:03:00Z"))
            #expect(rows[1]["value"] == nil)
            #expect(rows[2]["sample"] == .string("—"))
        }
    }

    @Test func rejectMixedOrConflictingSamples() throws {
        let history = HomeHistory(sensor:"sensor.st_air",instance:"Office") { _,_ in
            throw ComponentAdapterError.denied
        }
        let from = try HomeHistory.date(.string("2026-09-01T07:00:00Z"))
        func read(_ rows: String) throws -> [HomeHistory.Sample] {
            let body = try HomeHistory.decode(Data("[[\(rows)]]".utf8))
            return try history.samples(body,from:from,to:from.addingTimeInterval(3600),kind:"humidity",unit:"%")
        }
        let row = #"""
        {"entity_id":"sensor.st_air","state":"41","last_updated":"2026-09-01T07:10:00Z",
         "attributes":{"device_class":"humidity","unit_of_measurement":"%"}}
        """#
        #expect(try read(row + "," + row).count == 1)
        for (key,replacement,error) in [
            ("sensor.st_air","sensor.another",ComponentAdapterError.denied),
            ("41","42",.conflict), ("%","lx",.invalid), ("07:10","07:01",.invalid),
            ("07:10","08:10",.invalid), ("41","NaN",.invalid)
        ] {
            let changed = row.replacingOccurrences(of:key,with:replacement)
            #expect(throws: error) { try read(row + "," + changed) }
        }
    }
}
