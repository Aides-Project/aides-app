import Foundation
import Testing
@testable import AidesCore

struct ChatChartTests {
    private typealias Point = ChatChart.Point
    private let trend = #"{"kind":"line","title":"练习","sample":true,"points":[{"label":"Mon","y":20},{"label":"Tue"}]}"#

    @Test func everyKindRoundTripsWithoutAuthorityOrCachedDates() throws {
        for kind in ChatChart.Kind.allCases {
            let rows: [Point]
            switch kind {
            case .line, .area: rows = [.init(label: "A", y: 2), .init(label: "B")]
            case .bar, .horizontalBar, .stackedBar: rows = [.init(label: "A", series: "Expenses", y: -1)]
            case .pie, .donut: rows = [.init(label: "A", y: -1), .init(label: "B", y: 0)]
            case .histogram, .boxPlot: rows = [.init(y: -1), .init(y: -1)]
            case .scatter: rows = [.init(x: 1, y: 2)]
            case .timeline: rows = [.init(label: "开始", start: "2024-02-29T09:00:00.500Z")]
            case .gantt:
                rows = [.init(label: "A", start: "2025-03-09T01:30:00-08:00", end: "2025-03-09T03:30:00-07:00")]
            case .calendarHeatmap: rows = [.init(start: "2025-01-01T00:00:00+08:00", y: 10)]
            case .map, .route: rows = [.init(label: "A", latitude: -90, longitude: -180),
                                       .init(label: "B", latitude: 90, longitude: 180)]
            case .function, .parametric: rows = [.init(x: -1, y: 1), .init(x: 1, y: 0, move: true)]
            }
            let chart = try ChatChart(kind: kind, title: "图表", timeZone: "UTC", sample: true, points: rows)
            let data = try JSONEncoder().encode(chart)
            #expect(try ChatChart.decode(data) == chart)
            #expect(try JSONDecoder().decode(ChatChart.self, from: data) == chart)
            #expect(!String(decoding: data, as: UTF8.self).contains("startDate"))
            #expect(throws: StorageError.self) {
                try ChatChart(kind: kind, title: "Invalid", points: [.init()])
            }
        }
    }

    @Test func noUnknownFieldsLossyTypesOrImplicitZeros() throws {
        let chart = try ChatChart.decode(Data(trend.utf8))
        #expect(chart.sample && chart.points[1].y == nil)
        #expect(throws: StorageError.self) {
            try ChatChart(metadata: ComponentJSON.encoding(chart), points: [.init(x: 0, y: 0)])
        }
        for (source, replacement) in [
            (#""kind":"line""#, #""kind":"line","source":"trusted""#),
            (#""kind":"line""#, #""kind":"line","sampling":{}"#),
            (#""kind":"line""#, #""kind":"line","k\u0069nd":"pie""#),
            (#""kind":"line""#, #""kind":"line","xLabel":null"#),
            (#""y":20"#, #""y":20,"move":false"#), (#""y":20"#, #""y":20,"extra":1"#),
            (#""y":20"#, #""y":20,"y":1"#), ("true", "1"), ("true", "null"),
            ("20", #""20""#), ("20", "null"), ("20", "true"), ("20", "1e13"), ("20", "-1e13"),
            ("Mon", "bad\u{202e}label"), ("Mon", "   "), ("Mon", String(repeating: "a", count: 257))
        ] {
            let data = Data(trend.replacingOccurrences(of: source, with: replacement).utf8)
            #expect(throws: StorageError.self) { try ChatChart.decode(data) }
        }
        #expect(throws: StorageError.self) {
            try ChatChart.decode(Data(repeating: 0, count: ArtifactFormat.chart.maximumBytes + 1))
        }
    }

    @Test func pointSeriesAndNumericLimitsAgreeWithComponentPlots() throws {
        let full = Array(repeating: Point(x: 1e12, y: -1e12), count: 4096)
        let chart = try ChatChart(kind: .scatter, title: "Test", points: full)
        #expect(try ChatChart.decode(JSONEncoder().encode(chart)) == chart)
        let series = (0..<8).map { Point(series: "Group \($0)", x: 0, y: 2) }
        _ = try ChatChart(kind: .scatter, title: "Test", points: series)
        for rows in [[], full + [full[0]], series + [full[0]], [.init(x: .nan, y: 1)], [.init(x: 1, y: .infinity)]] {
            #expect(throws: StorageError.self) { try ChatChart(kind: .scatter, title: "Test", points: rows) }
        }
        for (name, coordinate, valid) in [("温度", -1e12, true), ("A", 1e12, true), ("X", 1e13, false),
                                           ("\u{202e}", 1, false), (String(repeating: "a", count: 81), 2, false)] {
            let points = [Point(series: name, x: coordinate, y: 0)]
            let raw: ComponentJSON = .object(["series": .array([.object([
                "name": .string(name), "style": .string("scatter"),
                "points": .array([.object(["x": .number(coordinate), "y": .number(0)])])
            ])])])
            #expect(((try? PlotData(raw)) != nil) == valid)
            #expect(((try? ChatChart(kind: .scatter, title: "Comparison", points: points)) != nil) == valid)
        }
    }

    @Test func instantsAreAbsoluteAndCoordinatesAreBounded() throws {
        let span = Point(label: "A", start: "2025-03-09T01:30:00-08:00", end: "2025-03-09T03:30:00-07:00")
        _ = try ChatChart(kind: .gantt, title: "DST", timeZone: "America/Los_Angeles", points: [span])
        let start = try #require(span.startDate)
        #expect(span.endDate?.timeIntervalSince(start) == 3_600)
        #expect(Point(start: "2025-03-09T01:30-0800").startDate == start)
        #expect(Point(start: "2025-03-09T09:30:00.250Z").startDate?.timeIntervalSince(start) == 0.25)
        #expect(throws: StorageError.self) {
            try ChatChart(kind: .gantt, title: "Bad", timeZone: "Invalid/Test", points: [span])
        }
        for point in [Point(label: "A", start: span.end, end: span.start), Point(label: "A", start: span.start),
                      Point(label: "A", start: span.start, end: "invalid")] {
            #expect(throws: StorageError.self) { try ChatChart(kind: .gantt, title: "Bad", points: [point]) }
        }
        for date in ["2025-03-09T01:30:00", "2025-02-29T08:00:00Z", "2025-03-09T01:30:00+14:01",
                     "2025-03-09T01:30:00Z ", "2025-03-09T24:00:00Z", "2025-03-09T01:60:00Z"] {
            #expect(throws: StorageError.self) {
                try ChatChart(kind: .timeline, title: "Bad", points: [.init(label: "A", start: date)])
            }
        }
        for row in [Point(label: "A", latitude: 91, longitude: 0), Point(label: "A", latitude: 0, longitude: -181),
                    Point(label: "A", x: 1, latitude: 10, longitude: 10)] {
            #expect(throws: StorageError.self) { try ChatChart(kind: .route, title: "Bad", points: [row]) }
        }
    }
}
