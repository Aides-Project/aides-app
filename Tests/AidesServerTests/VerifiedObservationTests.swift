import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct VerifiedObservationTests {
    private func chart(_ kind: String, _ csv: String, _ fields: [String: CJ] = [:]) -> ChatChart? {
        var request = fields
        request["kind"] = .string(kind)
        request["title"] = .string("Fake")
        guard let payload = VerifiedReplyTable(csv: csv)?.chart(.object(request)) else { return nil }
        return try? ChatChart(payload)
    }

    @Test func preservesRawOccurrencesAndUnitsWithoutImportingProposedStatistics() throws {
        let csv = "系列,分钟,单位,备注\n甲,3,min,private\n甲,3,min,x\n乙,-2,min,y\n甲,90,min,z"
        for kind in ["boxPlot", "histogram"] {
            let graph = try #require(chart(kind, csv, ["yLabel": .string("分钟")]))
            #expect(graph.kind.rawValue == kind && graph.title == "分钟" && graph.unit == "min")
            #expect(!graph.sample && graph.points.map(\.y) == [3, 3, -2, 90])
            #expect(graph.points.map(\.series) == ["甲", "甲", "乙", "甲"])
            #expect(graph.points.allSatisfy { $0.label == nil && $0.x == nil })
            #expect(chart(kind, "minutes\n1\n1\n3")?.points.map(\.y) == [1, 1, 3])
            #expect(chart(kind, "minutes,seconds\n3,180") == nil)
            #expect(chart(kind, "id,duration\n7,") == nil)
            #expect(chart(kind, "id\n1") == nil)
            for key in ["unit", "timeZone", "sample", "points", "xLabel", "series", "bins", "median"] {
                #expect(chart(kind, csv, ["yLabel": .string("分钟"), key: .string("Fake")]) == nil)
            }
        }
        let pairs = "latency,score,extra\n2,5,6\n2,3,2"
        let graph = try #require(chart("scatter", pairs, ["xLabel": .string("latency"), "yLabel": .string("score")]))
        #expect(graph.points.map(\.x) == [2, 2] && graph.points.map(\.y) == [5, 3])
        #expect(chart("scatter", pairs) == nil)
        #expect(chart("scatter", pairs, ["xLabel": .string("score"), "yLabel": .string("score")]) == nil)
    }

    @Test func rejectsPartialAmbiguousAndOutOfRangeObservations() {
        for invalid in ["", " ", "NaN", "1e-999", "Inf", "1e309", "1e13", "2 min", "1 2", "=2+2"] {
            for kind in ["histogram", "boxPlot", "scatter"] {
                #expect(chart(kind, "x,y\n2,2\n4," + invalid) == nil)
            }
            #expect(chart("scatter", "x,y\n2,2\n" + invalid + ",4") == nil)
            #expect(chart("calendarHeatmap", "start,y\n2026-05-01T00:00Z," + invalid) == nil)
        }
        for bad in ["x,y,Y\n1,2,3", "x,y,series,group\n1,2,a,b", "x,y,unit\n1,2,m\n1,2,h",
                    "x,y,series\n1,2,", "x,y,series\n" + (0...8).map { "1,2,s\($0)" }.joined(separator: "\n")] {
            #expect(chart("scatter", bad) == nil)
        }
    }

    @Test func intervalsUseOffsetsAndCalendarHeatUsesAConsistentSourceZone() throws {
        let schedule = """
        任务,开始,结束,时区
        跨日,2025-03-08T23:00-08:00,2025-03-09T03:00-07:00,America/Los_Angeles
        重叠,2025-03-09T01:30-08:00,2025-03-09T03:30-07:00,America/Los_Angeles
        回拨,2025-11-02T01:30-07:00,2025-11-02T01:30-08:00,America/Los_Angeles
        """
        for kind in ["timeline", "gantt"] {
            let graph = try #require(chart(kind, schedule))
            #expect(graph.timeZone == "America/Los_Angeles" && graph.points.map(\.label) == ["跨日", "重叠", "回拨"])
            let durations = try graph.points.map { try #require($0.endDate).timeIntervalSince(#require($0.startDate)) }
            #expect(durations == [10800, 3600, 3600])
            #expect(chart(kind, schedule, ["timeZone": .string("UTC")]) == nil)
        }
        let event = "label,start\nReview,2025-01-01T10:30Z"
        #expect(chart("timeline", event)?.timeZone == "UTC")
        #expect(chart("gantt", event) == nil)
        let habits = "start,y,timeZone\n2025-03-07T21:00Z,0,Asia/Tokyo\n2025-03-09T21:00Z,3,Asia/Tokyo"
        let graph = try #require(chart("calendarHeatmap", habits))
        #expect(graph.timeZone == "Asia/Tokyo" && graph.points.map(\.y) == [0, 3])
        #expect(graph.points.map(\.start) == ["2025-03-07T21:00Z", "2025-03-09T21:00Z"])
        #expect(chart("calendarHeatmap", habits + "\n2025-03-10T21:00Z,3,UTC") == nil)
    }

    @Test func rejectsImpossibleDatesMissingOffsetsAndInvertedIntervals() {
        for bad in ["2025-02-29T00:00Z", "2026-01-01T24:00Z", "2026-01-01T00:00", "2026-01-01T00:00+15:00", ""] {
            #expect(chart("timeline", "label,start\nReview," + bad) == nil)
        }
        #expect(chart("gantt", "label,start,end\nReview,2026-01-01T00:00Z,2026-01-01T02:00+03:00") == nil)
        #expect(chart("timeline", "label,start,timeZone\nReview,2026-01-01T00:00Z,Moon/Local") == nil)
        #expect(chart("calendarHeatmap", "start,date,y\n2026-01-01T00:00Z,2026-01-01T00:00Z,1") == nil)
    }
}
