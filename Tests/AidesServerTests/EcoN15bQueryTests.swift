import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN15bQueryTests {
    private let now = Date(timeIntervalSince1970: 1_798_243_200) // 2026-12-26 00:00 UTC
    private let flight = """
        {"ident":"JAL123","ident_iata":"JL123","fa_flight_id":"one","registration":"private",
         "origin":{"code_iata":"HND","timezone":"Asia/Tokyo"},"destination":{"code_iata":"ITM"},
         "scheduled_out":"2026-12-26T00:30:00Z","status":"Cancelled","cancelled":true,
         "actual_out":null,"diverted":false,"gate_origin":"private","flight_plan":{"remarks":"private"}}
        """
    private func query(_ patch: [String: CJ] = [:]) throws -> AeroFlightQuery {
        var fields: [String: CJ] = [
            "flight": .string("jl123"), "airport": .string("hnd"), "day": .string("2026-12-26"),
            "zone": .string("Asia/Tokyo"), "time": .string(""), "acceptCharge": .bool(true)
        ]
        fields.merge(patch) { _, new in new }
        return try AeroFlightQuery(.object(fields))
    }

    private func response(_ content: String, code: Int = 200) -> ServiceResponse {
        .init(status: code, headers: ["retry-after": "90"], body: Data(content.utf8))
    }

    private func project(_ rows: [String], time: String = "", next: Bool = false) async throws -> CJ {
        let body = "{\"flights\":[" + rows.joined(separator: ",") + "],\"links\":" +
            (next ? "{\"next\":\"https://untrusted.invalid\"}" : "null") + ",\"num_pages\":1}"
        return try await query(["time": .string(time)]).lookup(now: now) { _, _ in response(body) }
    }

    private func status(_ result: CJ) -> String? { result["summary"]?.arrayValue?.first?["outcome"]?.stringValue }

    @Test func onePageAndFilteredProjection() async throws {
        var count = 0
        let result = try await query().lookup(now: now) { path, query in
            count += 1
            #expect(path == ["flights", "JL123"])
            #expect(query.map(\.name) == ["ident_type", "max_pages", "start", "end"])
            #expect(query.compactMap(\.value) == ["designator", "1", "2026-12-25T15:00:00Z", "2026-12-26T14:59:59Z"])
            return response("{\"flights\":[" + flight + "],\"links\":null,\"num_pages\":1}")
        }
        #expect(count == 1)
        #expect(status(result) == "ok")
        let item = try #require(result["items"]?.arrayValue?.first)
        #expect(item["cancelled"] == .bool(true))
        #expect(item["actualOut"] == nil)
        #expect(item["flightStatus"] == .string("Cancelled"))
        #expect(result["summary"]?.arrayValue?.first?["source"]?.stringValue?.contains("FlightAware") == true)
        let encoded = try JSONEncoder().encode(result)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("private"))
    }

    @Test func rejectUnsafeBeforeBilling() async throws {
        #expect(throws: ComponentAdapterError.denied) { try query(["acceptCharge": .bool(false)]) }
        for patch: [String: CJ] in [["zone": .string("")], ["zone": .string("PST")],
            ["day": .string("2026-02-29")], ["time": .string("25:00")], ["airport": .string("../")],
            ["flight": .string("JL123?")], ["url": .string("https://example.invalid")],
            ["zone": .string("America/New_York"), "day": .string("2026-03-08"), "time": .string("02:30")]] {
            #expect(throws: ComponentAdapterError.invalid) { try query(patch) }
        }
        for day in ["2010-01-01", "2027-12-31"] {
            let blocked = try await query(["day": .string(day)]).lookup(now: now) { _, _ in
                Issue.record("Out-of-window flight sent to FlightAware")
                throw ComponentAdapterError.denied
            }
            #expect(status(blocked) == "outOfRange")
        }
    }

    @Test func avoidChargeOutsidePartialDayAndPreserveDST() async throws {
        for (day, time) in [("2026-12-24", "08:30"), ("2026-12-28", "09:30")] {
            let blocked = try await query(["day": .string(day), "time": .string(time)]).lookup(now: now) { _, _ in
                Issue.record("Out-of-window time sent to FlightAware")
                throw ComponentAdapterError.denied
            }
            #expect(status(blocked) == "outOfRange")
        }
        let spring = try query(["day": .string("2026-03-08"), "zone": .string("America/New_York")])
        let autumn = try query(["day": .string("2026-11-01"), "zone": .string("America/New_York")])
        #expect(spring.day.duration == 23 * 3600)
        #expect(autumn.day.duration == 25 * 3600)
    }

    @Test func sameNumberNeverSelectsFirstOrFetchesNextPage() async throws {
        let second = flight.replacingOccurrences(of: "\"one\"", with: "\"two\"")
            .replacingOccurrences(of: "T00:30", with: "T01:30")
        let other = flight.replacingOccurrences(of: "HND", with: "NRT")
        let moved = flight.replacingOccurrences(of: "Asia/Tokyo", with: "Asia/Shanghai")
        #expect(try await status(project([flight, second])) == "ambiguous")
        #expect(try await status(project([flight, flight])) == "ok")
        #expect(try await status(project([other])) == "empty")
        #expect(try await status(project([moved])) == "checkZone")
        #expect(try await status(project([])) == "empty")
        #expect(try await status(project([flight], next: true)) == "partial")
        let selected = try await project([flight, second], time: "10:30")
        #expect(selected["items"]?.arrayValue?.first?["scheduledOut"] == .string("2026-12-26T01:30:00Z"))
    }

    @Test func errorsNeverReplayOrExposeBodies() async throws {
        for (code, outcome) in [(401,"restricted"), (402,"restricted"), (403,"restricted"),
                                (429,"rateLimited"), (503,"unavailable")] {
            var calls = 0
            let result = try await query().lookup(now: now) { _, _ in
                calls += 1
                return response("provider-private", code: code)
            }
            #expect(calls == 1)
            #expect(status(result) == outcome)
            #expect(result["items"] == .array([]))
            if code == 429 { #expect(result["summary"]?.arrayValue?.first?["retryAfter"] == .int(90)) }
        }
        for failure in [ServiceTransportError.timeout, .connection] {
            var calls = 0
            let result = try await query().lookup(now: now) { _, _ in calls += 1; throw failure }
            #expect(calls == 1)
            #expect(status(result) == "unavailable")
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await query().lookup(now: now) { _, _ in throw ComponentAdapterError.denied }
        }
        await #expect(throws: CancellationError.self) {
            try await query().lookup(now: now) { _, _ in throw CancellationError() }
        }
        for malformed in ["{}", "{\"flights\":[],\"flights\":[]}", "{\"flights\":[{}]}"] {
            await #expect(throws: ComponentAdapterError.invalid) {
                try await query().lookup(now: now) { _, _ in response(malformed) }
            }
        }
    }
}
