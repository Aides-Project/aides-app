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
        let table = try #require(data.table(indices: [1, 2], language: .simplifiedChinese))
        #expect(table.columns == ["示例行", "系列", "标签 (Month)", "Y (Net) (USD)"])
        #expect(table.rows[0] == [.number(2), .string(" @demo"), .string("Feb"), .null])
        #expect(table.rows[1].last == .number(0))
        let csv = try await data.csv([0, 1], language: .english)
        #expect(String(decoding: csv, as: UTF8.self) ==
                "\"Sample row\",\"Series\",\"Label (Month)\",\"Y (Net) (USD)\"\r\n1,\"' @demo\",\"'=1\",-5\r\n2,\"' @demo\",\"Feb\",\r\n")
        #expect(data.table(indices: [-1], language: .english) == nil)
    }

    @Test func timeLabelsAndOffsetStringsUseTheirOwnColumns() async throws {
        let start = "2025-03-09T01:30-08:00", end = "2025-03-09T03:30-07:00"
        for kind in [ChatChart.Kind.timeline, .gantt] {
            let chart = try ChatChart(kind: kind, title: "Schedule", timeZone: "America/Los_Angeles",
                                      xLabel: "start", yLabel: "label", points: [
                .init(label: "Night", start: start, end: end),
                .init(label: "Check", start: "2025-03-09T03:15-07:00", end: "2025-03-09T04:00-07:00")
            ])
            let data = ChatChartData(chart: chart, sha256: "")
            let csv = try await data.csv([0, 1], language: .english)
            #expect(String(decoding: csv, as: UTF8.self) ==
                    "\"Source row\",\"Label\",\"Start\",\"End\"\r\n1,\"Night\",\"\(start)\",\"\(end)\"\r\n" +
                    "2,\"Check\",\"2025-03-09T03:15-07:00\",\"2025-03-09T04:00-07:00\"\r\n")
            let rows = try await data.projectedRows([1], language: .simplifiedChinese)
            #expect(rows.columns == ["原始行", "标签", "开始", "结束"])
            #expect(rows.rows.first?[1] == .string("Check"))
        }
        let instant = try ChatChart(kind: .timeline, title: "Events", xLabel: "timestamp", yLabel: "事件",
                                    points: [.init(label: "检查", start: start)])
        let table = try await ChatChartData(chart: instant, sha256: "").projectedRows([0], language: .simplifiedChinese)
        #expect(table.columns == ["原始行", "标签 (事件)", "开始 (timestamp)"])
        #expect(table.rows[0] == [.number(1), .string("检查"), .string(start)])
    }

    @Test func calendarLabelsAreIndependentOfTimeAndValue() async throws {
        let early = "2025-11-02T01:30-07:00", late = "2025-11-02T01:30-08:00"
        let chart = try ChatChart(kind: .calendarHeatmap, title: "Habits", timeZone: "America/Los_Angeles",
                                  xLabel: "date", yLabel: "Count", points: [
            .init(label: "First", start: early, y: 0), .init(label: "Second", start: late, y: 2)
        ])
        let data = ChatChartData(chart: chart, sha256: "")
        let table = try await data.projectedRows([0, 1], language: .simplifiedChinese)
        #expect(table.columns == ["原始行", "标签", "开始 (date)", "Y (Count)"])
        let csv = try await data.csv([1, 0], language: .english)
        #expect(String(decoding: csv, as: UTF8.self) ==
                "\"Source row\",\"Label\",\"Start (date)\",\"Y (Count)\"\r\n" +
                "2,\"Second\",\"\(late)\",2\r\n1,\"First\",\"\(early)\",0\r\n")
    }

    @Test func statisticalAndGeographicLabelsAreNotHorizontalCoordinates() throws {
        for kind in [ChatChart.Kind.histogram, .boxPlot] {
            let chart = try ChatChart(kind: kind, title: "Runs", xLabel: "Bins", yLabel: "Duration",
                                      points: [.init(label: "Sprint", y: 10)])
            let table = try #require(ChatChartData(chart: chart, sha256: "").table(indices: [0], language: .english))
            #expect(table.columns == ["Source row", "Label", "Y (Duration)"])
        }
        for kind in [ChatChart.Kind.map, .route] {
            let chart = try ChatChart(kind: kind, title: "Stops", xLabel: "lon", yLabel: "lat",
                                      points: [.init(label: "A", latitude: 10, longitude: 179)])
            let table = try #require(ChatChartData(chart: chart, sha256: "").table(indices: [0], language: .english))
            #expect(table.columns == ["Source row", "Label", "Latitude (lat)", "Longitude (lon)"])
            #expect(table.rows[0] == [.number(1), .string("A"), .number(10), .number(179)])
        }
    }

    @Test func rawTimesMapCoordinatesAndFunctionGaps() throws {
        let start = "2026-11-01T01:30:00-04:00", end = "2026-11-01T01:30:00-05:00"
        let chart = try ChatChart(kind: .gantt, title: "DST", timeZone: "America/New_York",
                                  points: [.init(label: "A", start: start, end: end)])
        let schedule = try #require(ChatChartData(chart: chart, sha256: "").table(indices: [0], language: .english))
        #expect(schedule.rows[0] == [.number(1), .string("A"), .string(start), .string(end)])
        let map = try ChatChart(kind: .route, title: "Points", points: [.init(label: "Origin", latitude: 0, longitude: -12.75)])
        let places = try #require(ChatChartData(chart: map, sha256: "").table(indices: [0], language: .simplifiedChinese))
        #expect(places.rows[0] == [.number(1), .string("Origin"), .number(0), .number(-12.75)])
        let plot = try ChatChart(kind: .function, title: "Input", xLabel: "X", yLabel: "X",
                                 points: [.init(x: -1, y: 1), .init(x: 1, y: 1, move: true)])
        let samples = try #require(ChatChartData(chart: plot, sha256: "").table(indices: [1], language: .english))
        #expect(samples.rows[0] == [.number(2), .number(1), .number(1), .bool(true)])
    }

    @Test func axisRolesPreserveUserTextAndMathematicalProducts() async throws {
        let plot = try ChatChart(kind: .function, title: "A · B", unit: "N · m",
                                 xLabel: "x", yLabel: "x · sin(x)", points: [
                                    .init(series: "Left · 1", x: 1, y: 3),
                                    .init(series: "Right · 2", x: 2, y: 5)
                                 ])
        let data = ChatChartData(chart: plot, sha256: "")
        let indices = data.indices(hiding: [0])
        let table = try await data.projectedRows(indices, language: .simplifiedChinese)
        #expect(table.columns == ["原始行", "系列", "X", "Y (x · sin(x)) (N · m)"])
        #expect(table.rows.first == [.number(2), .string("Right · 2"), .number(2), .number(5)])
        let csv = try await data.csv(indices, language: .english)
        let text = String(decoding: csv, as: UTF8.self)
        #expect(text.contains("x · sin(x)") && text.contains("N · m"))
        #expect(!text.contains("Left · 1") && text.contains("Right · 2"))
    }

    @Test func maximumProjectionAndInterleavedSeries() async throws {
        let points: [ChatChart.Point] = (0..<ChatChart.maxPoints).map {
            .init(label: "Point \($0)", series: String($0 % 8), x: Double($0), y: Double(-$0))
        }
        let chart = try ChatChart(kind: .scatter, title: "Full", points: points)
        let data = ChatChartData(chart: chart, sha256: "")
        let filtered = try await data.projectedRows(data.indices(hiding: [1, 3, 5, 7]), language: .english)
        #expect(filtered.rows.count == 2048)
        #expect(filtered.rows.last?.last == .number(-4094))
        #expect(data.table(indices: Array(points.indices), language: .english)?.totalRows == 4096)
    }

    #if DEBUG
    @Test func temporaryLanguageLocalizesTheProjectionWithoutChangingTheSource() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(component: UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let resources = try #require(DesktopResources.root)
        for name in ["Language.en.json", "Language.zh-Hans.json"] {
            try files.copyItem(at: resources.appending(component: name), to: root.appending(component: name))
        }
        let translations = """
        {"name":"Deutsch","messages":{
          "plot.column.source":"Quellzeile",
          "plot.visibleSeries":{"one":"[[1]] sichtbare Zeile","other":"[[1]] sichtbare Zeilen"},
          "plot.rowsShown":{"one":"[[1]] Zeile, davon [[2]] sichtbar","other":"[[1]] Zeilen, davon [[2]] sichtbar"}
        },"errors":{}}
        """
        try Data(translations.utf8).write(to: root.appending(component: "Language.de.json"))
        try await AppLanguage.$catalog.withValue(DesktopLanguageCatalog(root: root)) {
            let language = AppLanguage.match(["de-DE"])
            #expect(language.rawValue == "de")
            #expect(AppLanguage.match(["zh-Hant-HK"]) == .english)
            #expect(AppLanguage.match(["zh-Hans-CN"]) == .simplifiedChinese)
            let choice = PlotExportChoice.chat(filtered: true, rows: 1)
            #expect(choice.title(language: language) == "1 sichtbare Zeile")
            #expect(choice.label(png: false, language: language) == "Source rows (CSV)")
            #expect(L10n.plural("plot.rowsShown", count: 3, values: ["[[1]]%"], language: language)
                    == "3 Zeilen, davon [[1]]% sichtbar")
            let chart = try ChatChart(kind: .area, title: "Expenses", unit: "USD", xLabel: "Month", points: [
                .init(label: "Feb", y: 0), .init(label: "=1", y: -5.5)
            ])
            let data = ChatChartData(chart: chart, sha256: "")
            let localized = try await data.projectedRows([1, 0], language: language)
            let original = try await data.projectedRows([1, 0], language: .english)
            #expect(localized.columns == ["Quellzeile", "Label (Month)", "Y (USD)"])
            #expect(localized.rows == original.rows)
            let csv = try await data.csv([1, 0], language: language)
            #expect(String(decoding: csv, as: UTF8.self) ==
                    "\"Quellzeile\",\"Label (Month)\",\"Y (USD)\"\r\n2,\"'=1\",-5.5\r\n1,\"Feb\",0\r\n")
        }
    }
    #endif
}
