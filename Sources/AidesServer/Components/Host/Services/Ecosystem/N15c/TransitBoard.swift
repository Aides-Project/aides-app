import AidesCore
import Foundation

struct TransitBoard: Sendable {
    struct Review: Sendable {
        let schedule: TransitSchedule
        let reference: String
        let updated: Int
        let expires: Int
    }
    let reviews: [Review]
    let clock: @Sendable () -> Int
    let check: @Sendable () async throws -> Void
    let get: @Sendable (String) async throws -> ServiceResponse

    private func require(_ review: Review) async throws {
        try Task.checkCancellation()
        try await check()
        let now = clock()
        guard review.updated > 0, review.updated <= now, now < review.expires,
              TransitSchedule.valid(review.reference) else { throw ComponentAdapterError.denied }
    }

    private func read(_ name: String, review: Review) async throws -> TransitFeed {
        try await require(review)
        let response: ServiceResponse
        do { response = try await get(name) }
        catch ServiceTransportError.connection, ServiceTransportError.timeout { return .init(state: "offline") }
        catch ServiceTransportError.limit { return .init(state: "limit") }
        catch ServiceTransportError.response { return .init(state: "invalid") }
        try await require(review)
        switch response.status {
        case 200:
            return TransitFeed.parse(response.body, kind: name == "TripUpdates.json" ? "trip_update" : "alert",
                                     now: clock(), version: review.schedule.version)
        case 401, 403: return .init(state: "restricted")
        case 429: return .init(state: "rateLimited")
        default: return .init(state: "unavailable")
        }
    }

    func departures(route: String, stop: String, day: String, from: String) async throws -> CJ {
        try await check()
        let base = try TransitSchedule.epoch(day)
        guard TransitSchedule.valid(route), TransitSchedule.valid(stop),
              from.wholeMatch(of: /([0-3][0-9]|4[0-7]):[0-5][0-9]/) != nil else {
            throw ComponentAdapterError.invalid
        }
        var meta: [String:CJ] = ["source":.string("MassDOT · MBTA GTFS"), "route":.string(route),
                                 "stop":.string(stop), "day":.string(day)]
        let candidates = reviews.filter {
            $0.schedule.route == route && $0.schedule.day == day && $0.schedule.stop == stop
        }
        guard !candidates.isEmpty else {
            meta["status"] = .string(reviews.isEmpty ? "disabled" : "uncovered")
            return .object(["summary":.array([.object(meta)]), "items":.array([])])
        }
        guard candidates.count == 1, let review = candidates.first else { throw ComponentAdapterError.denied }
        try await require(review)
        let board = review.schedule
        let selected = try board.selected(from: from)
        let page = selected.prefix(12)
        meta["name"] = .string(board.name)
        meta["version"] = .string(board.version)
        meta["updated"] = .string(TransitSchedule.stamp(review.updated))
        meta["review"] = .string(review.reference)
        meta["status"] = .string(selected.isEmpty ? "empty" : selected.count > page.count ? "partial" : "ok")
        var predictions = TransitFeed(state: "outsideWindow")
        var notices = TransitFeed(state: "outsideWindow")
        let start = clock()
        if page.contains(where: { (start-3600...start+86400).contains(base + $0.seconds) }) {
            predictions = try await read("TripUpdates.json", review: review)
            if ["restricted","offline","rateLimited"].contains(predictions.state) {
                notices = TransitFeed(state: "notRequested")
            } else { notices = try await read("Alerts.json", review: review) }
        }
        try await require(review)
        let now = clock()
        if let time = predictions.time, now - time > 90 { predictions = .init(state: "stale", time: time) }
        meta["updates"] = .string(predictions.state)
        meta["alerts"] = .string(notices.state)
        if let time = predictions.time { meta["updatesAt"] = .string(TransitSchedule.stamp(time)) }
        if let time = notices.time { meta["alertsAt"] = .string(TransitSchedule.stamp(time)) }
        let rows: [CJ] = page.map { trip in
            let scheduled = base + trip.seconds
            let (state, delay) = predictions.prediction(board, trip: trip, scheduled: scheduled, now: now)
            var row: [String:CJ] = [
                "trip":.string(trip.id), "destination":.string(trip.destination),
                "scheduled":.string(TransitSchedule.stamp(scheduled)), "state":.string(state)
            ]
            if let delay {
                row["delay"] = .int(delay)
                row["expected"] = .string(TransitSchedule.stamp(scheduled + delay))
            }
            let alerts = notices.warnings(board, trip: trip, at: scheduled + (delay ?? 0))
            if let first = alerts.first {
                row["alert"] = .string(first)
                row["alertsCount"] = .int(alerts.count)
            }
            return .object(row)
        }
        try await require(review)
        return .object(["summary":.array([.object(meta)]), "items":.array(rows)])
    }
}
