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
            "widget": .object(["binding": .id(UUID()), "version": .int(1), "widgetRevision": .int(6)])]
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

extension HealthStatsTests {
    func reply(_ stats: HealthStatistics, rows: [CJ], status: String = "ok", window: Int = 0) -> CJ {
        let range = stats.query.window.ranges[window]
        return .object(["source": .string(stats.choice.provider.attribution), "resource": .string(stats.choice.resource),
                        "from": .string(range.lowerBound), "to": .string(range.upperBound),
                        "status": .string(status), "items": .array(rows)])
    }

    func sleep(_ day: Int, hours: Int?, id: String? = nil) -> CJ {
        let date = String(format: "2024-03-%02d", day)
        var fields: [String: CJ] = [
            "id": .string(id ?? date), "date": .string(date), "spanSeconds": .int(8 * 3600),
            "start": .string(date + "T00:00:00Z"), "end": .string(date + "T08:00:00Z")
        ]
        fields["asleepSeconds"] = hours.map { .int($0 * 3600) }
        return .object(fields)
    }

    @Test func nightlyDenominatorAndSparseComparison() throws {
        let q = try #require(HealthReviewQuery(request()))
        var stats = HealthStatistics(query: q, choice: q.choices[0])
        let nights = [sleep(6, hours: 6), sleep(7, hours: 7), sleep(8, hours: 8),
                      sleep(9, hours: 7), sleep(10, hours: 7)]
        let rows = nights + [nights[0], sleep(3, hours: 6)]
        _ = try stats.consume(reply(stats, rows: rows))
        let current = stats.column["current"]
        #expect(current?["valid"] == .int(5))
        #expect(current?["missing"] == .int(2))
        #expect(current?["total"] == .int(35 * 3600))
        #expect(current?["mean"] == .int(7 * 3600))
        #expect(stats.column["previous"]?["valid"] == .int(1))
        #expect(stats.column["delta"] == .int(3600))
    }

    @Test func dstFallbackMissingAndUnknown() throws {
        let q = try #require(HealthReviewQuery(request()))
        var stats = HealthStatistics(query: q, choice: q.choices[0])
        let spring: CJ = .object(["id": .string("night"), "start": .string("2024-03-09T23:00:00-08:00"),
                                  "end": .string("2024-03-10T07:00:00-07:00"), "spanSeconds": .int(25200),
                                  "asleepSeconds": .int(24000)])
        _ = try stats.consume(reply(stats, rows: [spring, sleep(11, hours: nil), sleep(12, hours: 0)]))
        let current = try #require(stats.column["current"])
        #expect(current["days"]?.list[4]["value"] == .int(24000))
        #expect(current["valid"] == .int(2))
        #expect(current["unknown"] == .int(1))
        #expect(current["mean"] == .int(12000))
        #expect(stats.column["delta"] == nil)
        let fall = try #require(HealthReviewQuery(request(["through": .string("2024-11-03")])))
        var november = HealthStatistics(query: fall, choice: fall.choices[0])
        let autumn: CJ = .object(["id": .string("night"), "start": .string("2024-11-02T23:00:00-07:00"),
                                  "end": .string("2024-11-03T07:00:00-08:00"), "spanSeconds": .int(32400)])
        _ = try november.consume(reply(november, rows: [autumn]))
        #expect(november.column["current"]?["mean"] == nil)
        #expect(november.column["current"]?["unknown"] == .int(1))
    }

    @Test func overlapIsNotAddedOrMergedAcrossProviders() throws {
        let q = try #require(HealthReviewQuery(request()))
        var first = HealthStatistics(query: q, choice: q.choices[0])
        var second = HealthStatistics(query: q, choice: q.choices[1])
        let raw = sleep(7, hours: 6)
        var other = try #require(raw.objectValue)
        other["device"] = .string("Pixel Watch")
        other["asleepSeconds"] = .int(21000)
        _ = try first.consume(reply(first, rows: [raw, sleep(7, hours: 5, id: "overlap")]))
        _ = try second.consume(reply(second, rows: [.object(other)]))
        #expect(first.column["current"]?["mean"] == nil)
        #expect(second.column["current"]?["mean"] == .int(21000))
        #expect(first.column["source"] == .string("Polar"))
        #expect(second.column["source"] == .string("Google Health"))
        #expect(second.column["origin"]?["metricPermission"] == .string("sleep"))
        #expect(second.column["origin"]?["captureDevices"] == .array([.string("Pixel Watch")]))
        #expect(first.column["origin"]?["captureDevices"] == .array([]))
        #expect(first.column["origin"]?["producer"] == .string("workspaceHost"))
        #expect(HealthReviewQuery.Provider(rawValue: HealthSummaryOrigin.Source.appleHealth.rawValue) == nil)
    }

    @Test func lateCorrectionsDropSensitiveFieldsAndPreserveMillis() throws {
        let q = try #require(HealthReviewQuery(request(["metric": .string("activity")])))
        var stats = HealthStatistics(query: q, choice: q.choices[0])
        func record(_ day: String, _ ms: Int) -> CJ {
            .object(["date": .string("2024-03-06"), "id": .string("one"), "durationMillis": .int(ms),
                     "modified": .string(day + "T05:15:00"), "start": .string("2024-03-06T02:00:00"),
                     "averageBpm": .int(130), "private": .string("excluded")])
        }
        let old = record("2024-03-06", 500), current = record("2024-03-07", 3600125)
        _ = try stats.consume(reply(stats, rows: [old, current, old]))
        #expect(stats.column["current"]?["mean"] == .number(3600.125))
        let detail = try #require(stats.column["current"]?["days"]?.list.first?["items"]?.list.first)
        #expect(detail["averageBpm"] == nil && detail["private"] == nil)
        var stale = HealthStatistics(query: q, choice: q.choices[0])
        let conflict = reply(stale, rows: [current, record("2024-03-07", 500)])
        #expect(throws: ComponentAdapterError.conflict) { _ = try stale.consume(conflict) }
    }

    @Test func sameDayScalesNeverSummed() throws {
        for unit in ["kg","lb"] {
            let q = try #require(HealthReviewQuery(request(["metric": .string("weight"), "unit": .string(unit),
                                                          "sources": .array([source("googlehealth")])])))
            var stats = HealthStatistics(query: q, choice: q.choices[0])
            func sample(_ device: String, _ value: Double, _ time: String) -> CJ {
                .object(["id": .string(device), "time": .string("2024-03-06T" + time + "+08:00"),
                         "device": .string(device), "value": .number(value), "unit": .string(unit)])
            }
            let rows = [sample("manual", 100, "08:00:00"), sample("scale", 110, "21:00:00")]
            _ = try stats.consume(reply(stats, rows: rows))
            #expect(stats.column["current"]?["mean"] == .int(105))
            #expect(stats.column["current"]?["unit"] == .string(unit))
            #expect(stats.column["current"]?["total"] == nil)
            #expect(stats.column["current"]?["days"]?.list.first?["items"]?.list.count == 2)
        }
    }

    @Test func partialAndRateLimitedNeverInventDeltas() throws {
        let q = try #require(HealthReviewQuery(request()))
        var partial = HealthStatistics(query: q, choice: q.choices[0])
        _ = try partial.consume(reply(partial, rows: [sleep(2, hours: 5), sleep(7, hours: 7)], status: "partial"))
        #expect(partial.column["delta"] == nil)
        for status in ["offline","rateLimited","empty"] {
            var stats = HealthStatistics(query: q, choice: q.choices[1])
            let more = try stats.consume(reply(stats, rows: [], status: status))
            #expect(!more)
            #expect(stats.column["status"] == .string(status))
            #expect(stats.column["current"]?["mean"] == nil)
        }
    }
}

extension HealthStatsTests {
    private func wearableSleep(_ id: String, _ start: String, _ end: String, seconds: Int = 7200) -> CJ {
        .object(["id": .string(id), "start": .string(start), "end": .string(end),
                 "device": .string("Fitbit"), "spanSeconds": .int(seconds), "asleepSeconds": .int(seconds)])
    }

    @Test func sleepOverlapSpanningWakeDatesExcludesBothDays() throws {
        let q = try #require(HealthReviewQuery(request()))
        var stats = HealthStatistics(query: q, choice: q.choices[1])
        let first = wearableSleep("first", "2024-03-07T21:30:00Z", "2024-03-07T23:30:00Z")
        let second = wearableSleep("second", "2024-03-07T23:00:00Z", "2024-03-08T01:00:00Z")
        _ = try stats.consume(reply(stats, rows: [second, first]))
        let current = try #require(stats.column["current"])
        #expect(current["mean"] == nil && current["total"] == nil)
        #expect(current["valid"] == .int(0) && current["unknown"] == .int(2))
        let days = try #require(current["days"]?.list.filter { $0["unknown"] == .bool(true) })
        #expect(days.map { $0["date"]?.text } == ["2024-03-07", "2024-03-08"])
        #expect(days.flatMap { $0["items"]?.list ?? [] }.map { $0["id"]?.text } == ["first", "second"])
    }

    @Test func overlapSpansPeriodAndRequestBoundaries() throws {
        for count in [7, 46] {
            let q = try #require(HealthReviewQuery(request(["days": .int(count), "through": .string(count == 7 ? "2024-03-12" : "2024-04-20")])))
            #expect(q.window.start == "2024-03-06")
            var stats = HealthStatistics(query: q, choice: q.choices[1])
            let before = wearableSleep("before", "2024-03-05T21:30:00Z", "2024-03-05T23:30:00Z")
            let after = wearableSleep("after", "2024-03-06T00:00:00+01:00", "2024-03-06T02:00:00+01:00")
            if q.window.ranges.count == 2 {
                _ = try stats.consume(reply(stats, rows: [after]))
                _ = try stats.consume(reply(stats, rows: [before], window: 1))
            } else {
                _ = try stats.consume(reply(stats, rows: [before, after]))
            }
            let result = stats.column
            for period in ["current", "previous"] {
                #expect(result[period]?["unknown"] == .int(1))
                #expect(result[period]?["mean"] == nil)
            }
            #expect(result["delta"] == nil)
        }
    }

    @Test func nestedSleepAndAdjacentAndIndependentSources() throws {
        let q = try #require(HealthReviewQuery(request()))
        var stats = HealthStatistics(query: q, choice: q.choices[1])
        let outer = wearableSleep("outer", "2024-03-07T21:00:00Z", "2024-03-08T08:00:00Z", seconds: 39600)
        let inner = wearableSleep("inner", "2024-03-07T21:30:00Z", "2024-03-07T23:30:00Z")
        let nested = wearableSleep("nested", "2024-03-08T04:00:00Z", "2024-03-08T06:00:00Z")
        let adjacent = wearableSleep("adjacent", "2024-03-08T08:00:00Z", "2024-03-08T10:00:00Z")
        _ = try stats.consume(reply(stats, rows: [nested, adjacent, outer, inner]))
        #expect(stats.column["current"]?["unknown"] == .int(2))

        var independent = HealthStatistics(query: q, choice: q.choices[0])
        _ = try independent.consume(reply(independent, rows: [sleep(8, hours: 7)]))
        #expect(independent.column["current"]?["mean"] == .int(25200))
        var touching = HealthStatistics(query: q, choice: q.choices[1])
        _ = try touching.consume(reply(touching, rows: [adjacent, outer]))
        #expect(touching.column["current"]?["unknown"] == .int(0))
        #expect(touching.column["current"]?["mean"] == .int(46800))
    }
}
