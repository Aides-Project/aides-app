import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

struct ChatTimeChartTests {
    typealias Grid = ChatTimePlot.CalendarGrid
    typealias Viewport = ChatTimePlot.Viewport

    private let box = CGRect(x: 40, y: 24, width: 640, height: 210)
    private let zone = "America/Los_Angeles"
    private let tasks: [ChatChart.Point] = [
        .init(label: "Test", series: "B", start: "2026-03-08T01:30-08:00", end: "2026-03-08T03:30-07:00"),
        .init(label: "Build", series: "A", start: "2026-03-07T23:30-08:00", end: "2026-03-08T04:30-07:00"),
        .init(label: "Deploy", series: "B", start: "2026-03-08T04:30-07:00", end: "2026-03-08T04:30-07:00")
    ]
    private let habits: [ChatChart.Point] = [
        .init(series: "A", start: "2026-11-01T01:30-07:00", y: -3),
        .init(series: "A", start: "2026-11-01T01:30-08:00", y: -1),
        .init(series: "B", start: "2026-11-01T06:30Z", y: 0),
        .init(series: "A", start: "2026-11-03T08:00Z", y: 5)
    ]

    @Test func overlappingTasksAcrossSpringTransitionUseElapsedTime() throws {
        let chart = try ChatChart(kind: .gantt, title: "Project", timeZone: zone, points: tasks)
        let plot = try #require(ChatTimePlot(chart: chart, visibleIndices: [0, 1, 2]))
        #expect(plot.entries.map(\.index) == [1, 0, 2])
        #expect(plot.duration == 4 * 3600)
        #expect(plot.position(plot.entries[1].start) == 0.5)
        #expect(plot.position(plot.entries[1].end) == 0.75)
        #expect(plot.entries[0].day + 1 == plot.entries[1].day)
        #expect(plot.next(after: 1, forward: true) == 1)
        let view = Viewport(box: box, zoom: 1, offset: .zero, calendar: false)
        for row in plot.entries.indices {
            let p = CGPoint(x: view.x(0.6), y: view.row(row, count: 3))
            #expect(view.hit(p, count: 3) == row)
        }
        let filtered = try #require(ChatTimePlot(chart: chart, visibleIndices: [1]))
        #expect(filtered.entries[0].series == 1)
        #expect(filtered.entries[0].index == 1)
    }

    @Test func repeatedLocalHourZeroAndMissingRemainDistinct() throws {
        let chart = try ChatChart(kind: .calendarHeatmap, title: "Practice", timeZone: zone, points: habits)
        let plot = try #require(ChatTimePlot(chart: chart, visibleIndices: [0, 1, 2, 3]))
        let view = Viewport(box: box, zoom: 1, offset: .zero, calendar: true)
        let grid = Grid(plot: plot, view: view, minimumWidth: 12)
        #expect(grid.columns == 2)
        #expect(grid.cells[5].peak == 0) // Saturday night in California
        #expect(grid.cells[6].peak == -1)
        #expect(grid.cells[6].rows.map { plot.entries[$0].index } == [0, 1])
        #expect(grid.cells[7].peak == nil)
        #expect(grid.cells[8].peak == 5)
        let sunday = CGPoint(x: grid.rect(6).midX, y: grid.rect(6).midY)
        #expect(grid.selection(at: sunday, after: nil, in: plot) == 0)
        #expect(grid.selection(at: sunday, after: 0, in: plot) == 1)
        #expect(grid.selection(at: sunday, after: 1, in: plot) == 0)
        let missing = CGPoint(x: grid.rect(7).midX, y: grid.rect(7).midY)
        #expect(grid.selection(at: missing, after: 1, in: plot) == nil)
        for i in grid.cells.indices {
            let rect = grid.rect(i)
            #expect(grid.hit(CGPoint(x: rect.midX, y: rect.midY)) == i)
            #expect(grid.range(i).lowerBound == plot.monday + i)
        }
        let utc = try ChatChart(kind: .calendarHeatmap, title: "UTC", points: habits)
        let utcPlot = try #require(ChatTimePlot(chart: utc, visibleIndices: [0, 1, 2, 3]))
        let utcGrid = Grid(plot: utcPlot, view: view, minimumWidth: 12)
        #expect(utcGrid.cells[5].peak == nil)
        #expect(utcGrid.cells[6].rows.count == 3)
        let filtered = try #require(ChatTimePlot(chart: chart, visibleIndices: [0, 1, 3]))
        #expect(Grid(plot: filtered, view: view, minimumWidth: 12).cells[5].peak == nil)
    }

    @Test func sparseMillenniaAndThousandsOfSamplesAreBounded() throws {
        var points = Array(repeating: ChatChart.Point(start: "1960-01-01T12:00Z", y: 1), count: ChatChart.maxPoints - 1)
        points.append(.init(start: "9999-12-31T12:00Z", y: 2))
        let chart = try ChatChart(kind: .calendarHeatmap, title: "Sparse", points: points)
        let plot = try #require(ChatTimePlot(chart: chart, visibleIndices: Array(points.indices)))
        let full = Viewport(box: box, zoom: 1, offset: .zero, calendar: true)
        let grid = Grid(plot: plot, view: full, minimumWidth: 20)
        #expect(grid.columns <= 32)
        #expect(grid.weeksPerColumn > 1)
        #expect(grid.cells.flatMap(\.rows).count == points.count)
        #expect(grid.cells[4].peak == 1) // Friday, before reference epoch
        let zoom = Viewport(box: box, zoom: 8, offset: .zero, calendar: true)
        let moved = Viewport(box: box, zoom: 8, offset: zoom.dragged(by: CGSize(width: -9999, height: -80)), calendar: true)
        #expect(moved.offset.height == 0)
        #expect(moved.offset.width == 0.875)
        let partial = Grid(plot: plot, view: moved, minimumWidth: 20)
        #expect(partial.cells.flatMap(\.rows) == [points.count - 1])
    }

    @Test func singletonAndInvalidInputs() throws {
        let point = ChatChart.Point(label: "Event", start: "2026-01-01T00:00Z")
        let chart = try ChatChart(kind: .timeline, title: "Milestone", points: [point])
        let plot = try #require(ChatTimePlot(chart: chart, visibleIndices: [0]))
        #expect(plot.position(plot.entries[0].start) == 0.5)
        #expect(plot.entries[0].start == plot.entries[0].end)
        #expect(ChatTimePlot(chart: chart, visibleIndices: []) == nil)
        #expect(ChatTimePlot(chart: chart, visibleIndices: [5]) == nil)
        #expect(throws: (any Error).self) { try ChatChart(kind: .gantt, title: "Missing end", points: [point]) }
        #expect(throws: (any Error).self) {
            try ChatChart(kind: .timeline, title: "Bad order", points: [
                .init(label: "Event", start: "2026-01-01T00:00Z", end: "2025-12-31T23:59Z")
            ])
        }
    }

    @Test @MainActor func nativeMarksDrawSynchronouslyAtBothSizes() throws {
        for narrow in [true, false] {
            var images: Set<Data> = []
            for kind: ChatChart.Kind in [.timeline, .gantt, .calendarHeatmap] {
                let points = kind == .calendarHeatmap ? habits : tasks
                let chart = try ChatChart(kind: kind, title: "Project", timeZone: zone, sample: true, points: points)
                let context = ChatChartContext(chart: chart, visibleIndices: Array(points.indices),
                                               selection: .constant(nil), zoom: .constant(1), resetID: 0,
                                               isExpanded: !narrow, language: narrow ? .simplifiedChinese : .english)
                let view = ChatTimeChart(context: context)
                    .frame(width: narrow ? 230 : 850)
                    .environment(\.desktopTypography, DesktopTypography(ui: narrow ? 20 : 13))
                    .environment(\.colorScheme, narrow ? .dark : .light)
                let image = try #require(ImageRenderer(content: view).cgImage)
                let crop = try #require(image.cropping(to: CGRect(x: 0, y: 50, width: image.width, height: 205)))
                let bytes = try #require(NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:]))
                images.insert(bytes)
            }
            #expect(images.count == 3)
        }
    }
}
