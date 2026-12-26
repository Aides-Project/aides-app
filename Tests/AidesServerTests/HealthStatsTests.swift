import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HealthStatsTests {
    func source(_ id: String) -> CJ {
        .object(["provider": .string(id), "binding": .id(UUID()), "version": .int(1),
                 "connector": .id(UUID()), "connectorVersion": .int(2), "connection": .id(UUID())])
    }

    func request(_ changes: [String: CJ] = [:]) -> CJ {
        let defaults: [String: CJ] = [
            "action": .string("healthReview"), "workspaceID": .id(UUID()), "installation": .id(UUID()),
            "area": .id(UUID()), "generation": .id(UUID()), "revision": .int(123),
            "presentationVersions": .array([.int(4)]), "days": .int(7), "through": .string("2024-03-12"),
            "metric": .string("sleep"), "sources": .array([source("polar"), source("googlehealth")])
        ]
        return .object(defaults.merging(changes) { _, new in new })
    }

    @Test func pairedWindows() throws {
        let query = try #require(HealthReviewQuery(request()))
        #expect(query.window.ranges == ["2024-02-28"..<"2024-03-13"])
        #expect(query.window.start == "2024-03-06")
        #expect(query.choices.map(\.operation) == ["sleep", "googlesleep"])
        let large = try #require(HealthWindow(days: 90, through: "2024-03-30"))
        #expect(large.ranges == ["2024-01-01"..<"2024-03-31", "2023-10-03"..<"2024-01-01"])
        #expect(HealthWindow(days: 91, through: "2024-03-30") == nil)
        #expect(HealthWindow(days: 1, through: "2025-02-29") == nil)
    }

    @Test func rejectForgedOrOverbroadInputs() {
        let invalid: [[String: CJ]] = [
            ["metric": .string("weight")], ["heartRate": .bool(false)], ["unit": .string("kg")],
            ["purpose": .string("storage")], ["caller": .string("agent")], ["project": .id(UUID())],
            ["sources": .array([])], ["sources": .array([source("apple")])],
            ["sources": .array([source("polar"), source("polar")])], ["revision": .null],
            ["metric": .string("weight"), "sources": .array([source("googlehealth")]), "unit": .string("g")]
        ]
        for change in invalid { #expect(HealthReviewQuery(request(change)) == nil) }
    }

    @Test func widgetOnlyReadsOneWeek() throws {
        var fields: [String: CJ] = ["sources": .array([source("polar")]),
            "widget": .object(["binding": .id(UUID()), "version": .int(1)])]
        #expect(HealthReviewQuery(request(fields)) == nil)
        fields["compare"] = .bool(false)
        let query = try #require(HealthReviewQuery(request(fields)))
        #expect(query.window.ranges == ["2024-03-06"..<"2024-03-13"])
        fields["days"] = .int(30)
        #expect(HealthReviewQuery(request(fields)) == nil)
    }

    @Test func metricSpecificProjection() throws {
        let query = try #require(HealthReviewQuery(request(["metric": .string("activity"), "heartRate": .bool(true)])))
        let inputs = query.choices.map { query.input($0, range: query.window.ranges[0]) }
        #expect(inputs[0]["heartRate"] == .string("yes"))
        #expect(inputs[0]["resource"] == .string("training"))
        #expect(inputs[1]["heartRate"] == nil)
        #expect(inputs[1]["resource"] == .string("activity"))
    }
}
