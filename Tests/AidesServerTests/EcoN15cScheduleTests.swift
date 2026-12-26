import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN15cScheduleTests {
    static let sample = Data("""
    {"version":"fake-v1","agency":"1","route":"R","type":3,"day":"20270201","stop":"S","station":"P","name":"Example",
     "trips":[{"id":"T","direction":0,"destination":"Example end","start":"24:00:00","sequence":2,
               "seconds":90000,"repeats":false}]}
    """.utf8)
    static func feed(_ kind: String, timestamp: Int, value: String) -> Data {
        Data("""
        {"header":{"gtfs_realtime_version":"2.0","timestamp":\(timestamp),"feed_version":"fake-v1"},
         "entity":[{"id":"E","\(kind)":\(value)}]}
        """.utf8)
    }

    @Test func gtfsServiceDayAndDST() throws {
        let winter = try TransitSchedule.epoch("20270201")
        #expect(TransitSchedule.stamp(winter + 90000) == "2027-02-02T01:00:00-05:00")
        let spring = try TransitSchedule.epoch("20260308")
        #expect(TransitSchedule.stamp(spring) == "2026-03-07T23:00:00-05:00")
        let fall = try TransitSchedule.epoch("20261101")
        #expect(TransitSchedule.stamp(fall) == "2026-11-01T01:00:00-04:00")
        #expect(throws: ComponentAdapterError.invalid) { try TransitSchedule.epoch("20270229") }
        let board = try JSONDecoder().decode(TransitSchedule.self, from: Self.sample)
        #expect(try board.selected(from: "25:00").count == 1)
        #expect(try board.selected(from: "25:01").isEmpty)
        #expect(throws: ComponentAdapterError.invalid) { try board.selected(from: "48:00") }
    }

    @Test func exactDepartureAndFreshness() throws {
        let board = try JSONDecoder().decode(TransitSchedule.self, from: Self.sample)
        let trip = try #require(board.trips.first)
        let scheduled = try TransitSchedule.epoch(board.day) + 90000
        let now = scheduled - 60
        let update = """
        {"trip":{"trip_id":"T","route_id":"R","start_date":"20270201"},
         "stop_time_update":[{"stop_id":"S","stop_sequence":2,"departure":{"delay":10,"time":\(scheduled+65)}}]}
        """
        func predict(_ record: String, age: Int = 0) -> (String, Int?) {
            let feed = Self.feed("trip_update", timestamp: now - age, value: record)
            return TransitFeed.parse(feed, kind: "trip_update", now: now, version: board.version)
                .prediction(board, trip: trip, scheduled: scheduled, now: now)
        }
        let (state, delay) = predict(update)
        #expect(state == "delayed" && delay == 65)
        for (target, replacement) in [("20270201","20270202"), ("\"T\"","\"T2\""), ("\"R\"","\"R2\""),
                                       ("\"S\"","\"S2\""), ("sequence\":2","sequence\":3"),
                                       ("departure\":{","departure\":{\"uncertainty\":300,")] {
            #expect(predict(update.replacingOccurrences(of: target, with: replacement)).0 == "scheduled")
        }
        #expect(predict(update, age: 91).0 == "scheduled")
        #expect(predict(update, age: -31).0 == "scheduled")
        let cancelled = #"{"trip":{"trip_id":"T","start_date":"20270201","schedule_relationship":"CANCELED"}}"#
        #expect(predict(cancelled).0 == "cancelled")
        let skipped = update.replacingOccurrences(of: "\"departure\"", with: "\"schedule_relationship\":\"SKIPPED\",\"departure\"")
        #expect(predict(skipped).0 == "skipped")
    }

    @Test func matchEveryAlertSelectorAndActiveInterval() throws {
        let board = try JSONDecoder().decode(TransitSchedule.self, from: Self.sample)
        let trip = try #require(board.trips.first)
        let alert = """
        {"informed_entity":[{"route_id":"R","stop_id":"P","direction_id":0,"route_type":3}],
         "active_period":[{"start":500,"end":600}],
         "header_text":{"translation":[{"language":"en","text":"Use platform B"}]}}
        """
        func notices(_ value: String, time: Int = 500) -> [String] {
            let feed = Self.feed("alert", timestamp: 450, value: value)
            return TransitFeed.parse(feed, kind: "alert", now: 470, version: board.version)
                .warnings(board, trip: trip, at: time)
        }
        #expect(notices(alert) == ["Use platform B"])
        #expect(notices(alert, time: 600).isEmpty)
        #expect(notices(alert.replacingOccurrences(of: "\"R\"", with: "\"Else\"")).isEmpty)
        #expect(notices(alert.replacingOccurrences(of: "id\":0", with: "id\":1")).isEmpty)
        let feed = Self.feed("alert", timestamp: 450, value: alert)
        #expect(TransitFeed.parse(feed, kind: "alert", now: 470, version: "other").state == "invalid")
        #expect(TransitFeed.parse(feed, kind: "alert", now: 1051, version: board.version).state == "stale")
    }
}
