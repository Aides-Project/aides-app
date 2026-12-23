import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AppleMapFixture {
    let workspace = UUID(), area = UUID(), installation = UUID(), binding = UUID(), target = UUID(), generation = UUID()
    let start = MapPoint(latitude: 1, longitude: -3)!
    let end = MapPoint(latitude: 1.1, longitude: -3.2)!
    var query: ComponentJSON { .object(["query": .string("Example City")]) }
    var trip: ComponentJSON { .object(["from": start.json, "to": end.json, "mode": .string("walking")]) }

    func call(_ operation: String, _ input: ComponentJSON, _ id: String, caller: String = "view",
              approve: Bool = true, generation: UUID? = nil, target: UUID? = nil,
              installation: UUID? = nil, binding: UUID? = nil, area: UUID? = nil, workspace: UUID? = nil,
              component: String = "maps") -> AppleInvocation {
        .init(workspace: workspace ?? self.workspace, origin: UUID(), host: UUID(), approver: approve ? UUID() : nil,
              target: target ?? self.target, area: area ?? self.area, project: nil, component: component,
              installation: installation ?? self.installation, binding: binding ?? self.binding,
              generation: generation ?? self.generation, resource: id, profile: "apple.maps", operation: operation,
              input: input, mutation: ["open", "locate"].contains(operation),
              authorization: operation == "selectSource", caller: caller)
    }

    func selection(_ actions: [String] = AppleMapGrant.actions) -> AppleSourceRequest {
        let input = ComponentJSON.object(["actions": .array(actions.map(ComponentJSON.string))])
        return .init(invocation: call("selectSource", input, "", approve: false),
                     actions: actions, expires: .distantFuture, validate: {})
    }
}

struct AppleMapsContractTests {
    let f = AppleMapFixture()

    @Test func rolesAndScopeMustStayBoundToTheReview() throws {
        let id = try AppleMapGrant.selection(f.selection(["search"])).resourceID
        #expect(try AppleMapAction(f.call("search", f.query, id, caller: "agent")) == .search("Example City", addressesOnly: false))
        for call in [
            f.call("search", f.query, id, approve: false), f.call("search", f.query, id, generation: UUID()),
            f.call("search", f.query, id, target: UUID()), f.call("search", f.query, id, installation: UUID()),
            f.call("search", f.query, id, binding: UUID()), f.call("search", f.query, id, workspace: UUID()),
            f.call("search", f.query, id, area: UUID()), f.call("search", f.query, id, component: "other"),
            f.call("geocode", f.query, id), f.call("locate", .object([:]), id),
            f.call("search", f.query, "11111" + id.dropFirst(5))
        ] {
            #expect(throws: AppleFailure.unauthorized) { try AppleMapAction(call) }
        }
        for actions in [[], ["locate", "locate"], ["navigate"]] {
            #expect(throws: AppleFailure.invalid) { try AppleMapGrant.selection(f.selection(actions)) }
        }
    }

    #if DEBUG
    @Test func localizedAppleMapsGrant() throws {
        let suite = "AppleMapGrant-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let copy = DesktopLocalization(preferences: defaults)
        try DesktopLocalization.$shared.withValue(copy) {
            copy.language = .simplifiedChinese
            let chinese = try AppleMapGrant.selection(f.selection())
            #expect(chinese.label == "Apple 地图")
            copy.language = .english
            let english = try AppleMapGrant.selection(f.selection())
            #expect(english.label == "Apple Maps")
        }
    }
    #endif

    @Test func explicitPointsAndClosedInputs() throws {
        let id = try AppleMapGrant.selection(f.selection()).resourceID
        #expect(try AppleMapAction(f.call("geocode", f.query, id)) == .search("Example City", addressesOnly: true))
        #expect(try AppleMapAction(f.call("route", f.trip, id)) == .route(f.start, f.end, walking: true))
        #expect(try AppleMapAction(f.call("open", .object(["to": f.end.json]), id)) == .open(f.end))
        for call in [
            f.call("locate", .object([:]), id, caller: "agent"), f.call("route", f.trip, id, caller: "widget"),
            f.call("search", .object(["query": .string("A\nB")]), id),
            f.call("open", .object(["to": f.end.json, "url": .string("file:///")]), id),
            f.call("route", .object(["from": f.start.json, "to": f.start.json, "mode": .string("driving")]), id),
            f.call("route", .object(["to": f.end.json, "mode": .string("walking")]), id)
        ] { #expect(throws: AppleFailure.invalid) { try AppleMapAction(call) } }
    }

    @Test func replyKeepsAmbiguityAndOmitsExcessResults() throws {
        let places = (0..<12).map { AppleMapCandidate(name: "Market", address: "Street \($0)", point: $0 == 0 ? f.start : f.end) }
        let result = try AppleMapReply.places(places).projection(for: "search")
        guard case .places(let values) = MapProjection(operation: "search", data: result) else {
            Issue.record("Missing search results")
            return
        }
        #expect(values.count == 10)
        #expect(values[0].name == values[1].name && values[0].point != values[1].point)
        #expect(throws: AppleFailure.unavailable) {
            try AppleMapReply.route([], meters: 12, seconds: 90).projection(for: "route")
        }
        #expect(throws: AppleFailure.unavailable) {
            try AppleMapReply.route([f.start, f.end], meters: 12, seconds: .nan).projection(for: "route")
        }
        #expect(throws: AppleFailure.unavailable) { try AppleMapReply.opened.projection(for: "locate") }
    }
}
