import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatChartDataTests {
    @Test func onlyStrictChartArtifactsCanBackTheView() async throws {
        let chart = try ChatChart(kind: .bar, title: "Prices", points: [.init(label: "A", y: -11)])
        let json = try JSONEncoder().encode(chart)
        let access = ArtifactAccess(workspaceID: UUID(), areaID: nil, chatID: UUID(), messageID: UUID(),
                                    reference: .init(id: UUID(), revision: 1), purpose: .display)
        func file(_ format: ArtifactFormat) -> ArtifactDownload {
            let descriptor = ArtifactDescriptor(access: access, format: format, byteCount: json.count,
                                                sha256: ArtifactFormat.digest(json), expiresAt: nil)
            return ArtifactDownload(descriptor: descriptor, data: json)
        }
        let valid = try await ChatChartData.load(file(.chart))
        #expect(valid.chart == chart)
        #expect(valid.sha256 == ArtifactFormat.digest(json))
        do {
            _ = try await ChatChartData.load(file(.json))
            Issue.record("A JSON artifact cannot act as a chart.")
        } catch is CancellationError {}
    }

    @Test func seriesIdentityAndOriginalOffsets() throws {
        let chart = try ChatChart(kind: .line, title: "Three", points: [
            .init(label: "A", series: "Tea", y: 1), .init(label: "A", y: 22),
            .init(label: "B", series: "Tea", y: 3), .init(label: "B", series: "Coffee", y: 0)
        ])
        let data = ChatChartData(chart: chart, sha256: "")
        #expect(data.names == ["Tea", nil, "Coffee"])
        var filter = ChatChartFilter()
        filter.selected = 3
        filter.zoom = 4
        filter.toggle(0, in: data)
        #expect(filter.selected == 3)
        #expect(data.indices(hiding: filter.hidden) == [1, 3])
        filter.toggle(2, in: data)
        #expect(filter.selected == nil)
        filter.toggle(1, in: data)
        #expect(data.indices(hiding: filter.hidden) == [1])
        filter.reset()
        #expect(filter.hidden.isEmpty)
        #expect(filter.resetID == 1 && filter.zoom == 1 && filter.selected == nil)
    }

    @Test func monthlyGapsUnitsAndFormulaSafeText() async throws {
        let chart = try ChatChart(kind: .area, title: "Expenses", unit: "USD", xLabel: "Month",
                                  yLabel: "Net", sample: true, points: [
            .init(label: "=1", series: " @demo", y: -5), .init(label: "Feb", series: " @demo"),
            .init(label: "Mar", series: " @demo", y: 0)
        ])
        let data = ChatChartData(chart: chart, sha256: "")
        let table = try #require(data.table(indices: [1, 2], chinese: true))
        #expect(table.columns == ["示例行", "系列", "标签 · Month", "Y · Net (USD)"])
        #expect(table.rows[0] == [.number(2), .string(" @demo"), .string("Feb"), .null])
        #expect(table.rows[1].last == .number(0))
        let csv = try await data.csv([0, 1], chinese: false)
        #expect(String(decoding: csv, as: UTF8.self) ==
                "\"Sample row\",\"Series\",\"Label · Month\",\"Y · Net (USD)\"\r\n1,\"' @demo\",\"'=1\",-5\r\n2,\"' @demo\",\"Feb\",\r\n")
        #expect(data.table(indices: [-1], chinese: false) == nil)
    }

    @Test func rawTimesMapCoordinatesAndFunctionGaps() throws {
        let start = "2026-11-01T01:30:00-04:00", end = "2026-11-01T01:30:00-05:00"
        let chart = try ChatChart(kind: .gantt, title: "DST", timeZone: "America/New_York",
                                  points: [.init(label: "A", start: start, end: end)])
        let schedule = try #require(ChatChartData(chart: chart, sha256: "").table(indices: [0], chinese: false))
        #expect(schedule.rows[0] == [.number(1), .string("A"), .string(start), .string(end)])
        let map = try ChatChart(kind: .route, title: "Points", points: [.init(label: "Origin", latitude: 0, longitude: -12.75)])
        let places = try #require(ChatChartData(chart: map, sha256: "").table(indices: [0], chinese: true))
        #expect(places.rows[0] == [.number(1), .string("Origin"), .number(0), .number(-12.75)])
        let plot = try ChatChart(kind: .function, title: "Input", xLabel: "X", yLabel: "X",
                                 points: [.init(x: -1, y: 1), .init(x: 1, y: 1, move: true)])
        let samples = try #require(ChatChartData(chart: plot, sha256: "").table(indices: [1], chinese: false))
        #expect(samples.rows[0] == [.number(2), .number(1), .number(1), .bool(true)])
    }

    @Test func maximumProjectionAndInterleavedSeries() async throws {
        let points: [ChatChart.Point] = (0..<ChatChart.maxPoints).map {
            .init(label: "Point \($0)", series: String($0 % 8), x: Double($0), y: Double(-$0))
        }
        let chart = try ChatChart(kind: .scatter, title: "Full", points: points)
        let data = ChatChartData(chart: chart, sha256: "")
        let filtered = try await data.projectedRows(data.indices(hiding: [1, 3, 5, 7]), chinese: false)
        #expect(filtered.rows.count == 2048)
        #expect(filtered.rows.last?.last == .number(-4094))
        #expect(data.table(indices: Array(points.indices), chinese: false)?.totalRows == 4096)
    }
}
