import AidesCore
import Foundation

enum EcoN15c: ServiceAdapter {
    static let routes: [ServiceRoute] = [
        .init(profile: "gtfs", operation: "departures", action: "read", origin: "https://cdn.mbta.com",
              endpoint: .publicAPI("https://cdn.mbta.com/realtime"), methods: [], scopes: [],
              callers: ["view"], inputs: ["resource", "stop", "serviceDay", "from"], uses: [.display])
    ]

    // Operator-approved static slices and the matching time-limited use review.
    // No service data distributed before MassDOT terms have been accepted.
    static let approved: [TransitBoard.Review] = []

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        guard session.route.profile == "gtfs", session.route.operation == "departures",
              request.binding.entry == "gtfs", request.caller == "view", request.action == "read",
              request.purposeGrant?.allowed.contains(.display) == true,
              let route = request.selector, request.settings["resources"] == .array([.string(route)]),
              request.input["resource"] == nil || request.input["resource"] == .string(route),
              let day = request.input["serviceDay"]?.stringValue, let stop = request.input["stop"]?.stringValue,
              let from = request.input["from"]?.stringValue else { throw ComponentAdapterError.denied }
        let client = TransitBoard(reviews: approved, clock: { Int(Date.now.timeIntervalSince1970) },
                                  check: { try await session.check() }) { name in
            try await session.send(.get, path: [name], headers: ["Accept":"application/json"], limit: 4 << 20)
        }
        return try await client.departures(route: route, stop: stop, day: day, from: from)
    }
}
