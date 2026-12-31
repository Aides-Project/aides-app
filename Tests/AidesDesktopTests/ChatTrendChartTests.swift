import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

struct ChatTrendChartTests {
    private typealias Viewport = ChatTrendPlot.Viewport
    private let box = CGRect(x: 50, y: 12, width: 500, height: 180)

    @Test func dailyTemperatureSkipsLeapDayAndExplicitMissingRows() throws {
        for kind in [ChatChart.Kind.line, .area] {
            let chart = try ChatChart(kind: kind, title: "Temperature", unit: "°C", timeZone: "America/New_York",
                                      sample: true, points: [
                .init(label: "2024-02-28", series: "A", y: 14), .init(label: "2024-02-28", series: "B", y: 9),
                .init(label: "2024-02-29", series: "B", y: 0), .init(label: "2024-03-01", series: "A", y: 7),
                .init(label: "2024-03-01", series: "B"), .init(label: "2024-03-02", series: "A", y: 13),
                .init(label: "2024-03-02", series: "B", y: -2)
            ])
            let plot = try ChatTrendPlot(chart: chart, visibleIndices: Array(chart.points.indices))
            #expect(plot.hasGaps && plot.values == -2...14)
            #expect(plot.series[0].map(\.startsRun) == [true, true, false])
            #expect(plot.series[1].map(\.startsRun) == [true, false, true, true])
            #expect(plot.series[1].map(\.y) == [9, 0, nil, -2])
            #expect(plot.series[0][1].x - plot.series[0][0].x == 2)
            let data = ChatChartData(chart: chart, sha256: "fixture")
            let filtered = try ChatTrendPlot(chart: chart, visibleIndices: data.indices(hiding: [0]))
            #expect(filtered.series[0].isEmpty)
            let view = Viewport(plot: filtered, box: box, zoom: 1, offset: 0)
            for point in filtered.series[1] {
                #expect(view.nearest(view.position(point)) == point.index)
            }
        }
    }

    @Test func orderedCategoriesMonthlyGapAndZeroBaseline() throws {
        let labels = ["Z", "A", "B"]
        for kind in [ChatChart.Kind.line, .area] {
            let chart = try ChatChart(kind: kind, title: "Expenses", points: [
                .init(label: "Z", series: "A", y: 8), .init(label: "A", series: "B", y: 4),
                .init(label: "B", series: "A", y: 2)
            ])
            let plot = try ChatTrendPlot(chart: chart, visibleIndices: [0, 2])
            #expect(plot.ticks.map(\.label) == labels)
            #expect(plot.series[0].map(\.startsRun) == [true, true])
            #expect(plot.y.lowerBound == (kind == .area ? 0 : 2))
        }
        let monthly = try ChatChart(kind: .line, title: "月度", points: [
            .init(label: "2026-01", y: 12), .init(label: "2025-12", y: 4), .init(label: "2026-03", y: 9)
        ])
        let series = try ChatTrendPlot(chart: monthly, visibleIndices: [0, 1, 2]).series[0]
        #expect(series.map(\.index) == [1, 0, 2])
        #expect(series.map(\.startsRun) == [true, false, true])
    }

    @Test func emptyAmbiguousAndSingleton() throws {
        let invalid: [[ChatChart.Point]] = [
            [.init(label: "Mon")],
            [.init(label: "A", y: 19), .init(x: 1, y: 2)],
            [.init(label: "Mon", y: 1), .init(label: "Mon", y: 2)]
        ]
        for points in invalid {
            let chart = try ChatChart(kind: .line, title: "Sample", points: points)
            #expect(throws: ChatTrendPlot.Failure.self) {
                try ChatTrendPlot(chart: chart, visibleIndices: Array(points.indices))
            }
        }
        let chart = try ChatChart(kind: .area, title: "Zero", points: [.init(label: "Mon", y: 0)])
        let plot = try ChatTrendPlot(chart: chart, visibleIndices: [0])
        let view = Viewport(plot: plot, box: box, zoom: 1, offset: 0)
        #expect(view.position(plot.series[0][0]) == CGPoint(x: box.midX, y: box.midY))
    }

    @Test func numericZoomPanAndLargeData() throws {
        let chart = try ChatChart(kind: .line, title: "Raw", points: (0..<ChatChart.maxPoints).map {
            ChatChart.Point(x: Double($0), y: Double($0) / 20)
        })
        let plot = try ChatTrendPlot(chart: chart, visibleIndices: Array(chart.points.indices))
        let zoom = Viewport(plot: plot, box: box, zoom: 10, offset: 0)
        #expect(zoom.zoom == 8)
        let sample = plot.series[0][0]
        #expect(zoom.nearest(zoom.position(sample)) == nil)
        let moved = Viewport(plot: plot, box: box, zoom: 8, offset: zoom.dragged(10_000))
        #expect(moved.nearest(moved.position(sample)) == 0)
        let restored = Viewport(plot: plot, box: box, zoom: 1, offset: moved.offset)
        #expect(restored.offset == 0)
        #expect(restored.position(sample).x == box.minX)
    }

    @Test @MainActor func actualSwiftUIAreaAndLineNeverBridgeMissingDay() throws {
        func pixels(kind: ChatChart.Kind, gap: Bool, dark: Bool) throws -> Data {
            let points: [ChatChart.Point] = [
                .init(label: "2026-01-01", y: 0), .init(label: "2026-01-02", y: 8),
                .init(label: "2026-01-03", y: gap ? nil : 8), .init(label: "2026-01-04", y: 8),
                .init(label: "2026-01-05", y: 10)
            ]
            let chart = try ChatChart(kind: kind, title: "Daily", sample: true, points: points)
            let context = ChatChartContext(chart: chart, visibleIndices: Array(points.indices),
                                           selection: .constant(nil), zoom: .constant(1), resetID: 0,
                                           isExpanded: false, language: dark ? .simplifiedChinese : .english)
            let graphic = ChatTrendChart(context: context).frame(width: dark ? 250 : 600)
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.desktopTypography, DesktopTypography(ui: dark ? 20 : 13))
            let image = try #require(ImageRenderer(content: graphic).cgImage)
            let region = CGRect(x: image.width / 2 + 15, y: 35, width: 25, height: 90)
            let crop = try #require(image.cropping(to: region))
            return try #require(NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:]))
        }
        for dark in [false, true] {
            let gap = try pixels(kind: .line, gap: true, dark: dark)
            let filledGap = try pixels(kind: .area, gap: true, dark: dark)
            let continuous = try pixels(kind: .line, gap: false, dark: dark)
            let filled = try pixels(kind: .area, gap: false, dark: dark)
            #expect(gap == filledGap)
            #expect(gap != continuous)
            #expect(continuous != filled)
        }
    }
}

extension ChatTrendChartTests {
    @MainActor @Observable fileprivate final class Selection {
        var value: Int?
    }

    private struct FilteredTrend: View {
        let chart: ChatChart
        @Bindable var selection: Selection

        var body: some View {
            let context = ChatChartContext(chart: chart, visibleIndices: [1, 3, 5],
                                           selection: $selection.value,
                                           zoom: .constant(1), resetID: 0, isExpanded: false, language: .english)
            ChatTrendChart(context: context).frame(width: 600)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TREND_WINDOW"] == "1"))
    @MainActor func filteredWindowKeyboardSelectsOriginalRows() async throws {
        _ = NSApplication.shared
        let chart = try ChatChart(kind: .line, title: "Temperature", unit: "°C", sample: true, points: [
            .init(label: "Mon", series: "A", y: 4), .init(label: "Mon", series: "B", y: 8),
            .init(label: "Tue", series: "A", y: 2), .init(label: "Tue", series: "B"),
            .init(label: "Wed", series: "A", y: 3), .init(label: "Wed", series: "B", y: 6)
        ])
        let selection = Selection()
        let host = NSHostingView(rootView: FilteredTrend(chart: chart, selection: selection))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        // Dispatch only to the isolated hosting window. No system-wide events.
        window.makeFirstResponder(host)
        for expected in [1, 3, 5] {
            let arrow = String(KeyEquivalent.rightArrow.character)
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: arrow, charactersIgnoringModifiers: arrow, isARepeat: false, keyCode: 124))
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(80))
            #expect(selection.value == expected)
        }
    }
}
