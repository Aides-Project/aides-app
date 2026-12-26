import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor TransitServer {
    let scenario: String
    let now: Int
    var requests = [String]()
    var revoked = false
    init(_ scenario: String, now: Int) { self.scenario = scenario; self.now = now }

    func check() throws {
        if revoked { throw ComponentAdapterError.denied }
    }

    func read(_ name: String) throws -> ServiceResponse {
        requests.append(name)
        if scenario == "revoked" { revoked = true }
        if scenario == "offline" { throw ServiceTransportError.connection }
        if scenario == "timeout" { throw ServiceTransportError.timeout }
        if scenario == "oversize" { throw ServiceTransportError.limit }
        if scenario == "invalid" { return .init(status: 200, headers: [:], body: Data("{}".utf8)) }
        if let status = Int(scenario) { return .init(status: status, headers: [:], body: Data()) }
        let body: Data
        if name == "TripUpdates.json" {
            let trip = #"{"trip":{"trip_id":"T","start_date":"20270201","schedule_relationship":"CANCELED"}}"#
            body = EcoN15cScheduleTests.feed("trip_update", timestamp: now, value: trip)
        } else {
            let alert = #"{"header_text":{"translation":[{"text":"Example notice"}]},"informed_entity":[{"route_id":"R"}]}"#
            body = EcoN15cScheduleTests.feed("alert", timestamp: now, value: alert)
        }
        return .init(status: 200, headers: [:], body: body)
    }

    nonisolated func client(_ enabled: Bool = true, expiresIn: Int = 60) throws -> TransitBoard {
        let slice = try JSONDecoder().decode(TransitSchedule.self, from: EcoN15cScheduleTests.sample)
        let review = TransitBoard.Review(schedule: slice, reference: "test-only", updated: now-3600, expires: now+expiresIn)
        return TransitBoard(reviews: enabled ? [review] : [], clock: { self.now },
                            check: { try await self.check() }, get: { try await self.read($0) })
    }
}

struct EcoN15cBoardTests {
    @Test func noNetworkWithoutGrantAndCoverage() async throws {
        let route = try #require(EcoN15c.routes.first)
        #expect(route.callers == ["view"] && route.uses == [.display] && route.requiresResource)
        #expect(EcoN15c.approved.isEmpty)
        let server = TransitServer("grants", now: 1801548000)
        let inactive = try await server.client(false).departures(route: "R", stop: "S", day: "20270201", from: "00:00")
        #expect(inactive["summary"]?.arrayValue?.first?["status"] == .string("disabled"))
        let missing = try await server.client().departures(route: "Q", stop: "S", day: "20270201", from: "00:00")
        #expect(missing["summary"]?.arrayValue?.first?["status"] == .string("uncovered"))
        let empty = try await server.client().departures(route: "R", stop: "S", day: "20270201", from: "26:00")
        #expect(empty["summary"]?.arrayValue?.first?["status"] == .string("empty"))
        await #expect(throws: ComponentAdapterError.denied) {
            try await server.client(expiresIn: 0).departures(route: "R", stop: "S", day: "20270201", from: "00:00")
        }
        await #expect(throws: ComponentAdapterError.invalid) {
            try await server.client().departures(route: "R", stop: "https://example.test", day: "20270201", from: "00:00")
        }
        #expect(await server.requests.isEmpty)
    }

    @Test func dynamicAndStaticFallbacks() async throws {
        let time = try TransitSchedule.epoch("20270201") + 89900
        for (fault, state) in [("offline","offline"), ("timeout","offline"), ("401","restricted"), ("403","restricted"),
                               ("429","rateLimited"), ("500","unavailable"), ("invalid","invalid"), ("oversize","limit")] {
            let server = TransitServer(fault, now: time)
            let value = try await server.client().departures(route: "R", stop: "S", day: "20270201", from: "25:00")
            #expect(value["summary"]?.arrayValue?.first?["updates"] == .string(state))
            let row = try #require(value["items"]?.arrayValue?.first)
            #expect(row["state"] == .string("scheduled") && row["expected"] == nil)
            if ["offline","rateLimited","restricted"].contains(state) {
                #expect(await server.requests == ["TripUpdates.json"])
            }
        }
        let server = TransitServer("ok", now: time)
        let value = try await server.client().departures(route: "R", stop: "S", day: "20270201", from: "25:00")
        let row = try #require(value["items"]?.arrayValue?.first)
        #expect(row["state"] == .string("cancelled"))
        #expect(row["alert"] == .string("Example notice"))
        #expect(await server.requests == ["TripUpdates.json","Alerts.json"])
        let revoked = TransitServer("revoked", now: time)
        await #expect(throws: ComponentAdapterError.denied) {
            try await revoked.client().departures(route: "R", stop: "S", day: "20270201", from: "00:00")
        }
        #expect(await revoked.requests == ["TripUpdates.json"])
    }
}
