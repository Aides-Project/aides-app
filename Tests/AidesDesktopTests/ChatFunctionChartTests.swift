import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

struct ChatFunctionChartTests {
    private typealias Viewport = ChatFunctionPlot.Viewport
    private let box = CGRect(x: 73, y: 13, width: 620, height: 207)

    @Test func sinePanZoomAndSampleSelection() throws {
        let chart = try ChatChart(kind: .function, title: "Sine", sample: true, points: (0...200).map { i in
            let x = Double(i - 100) * .pi / 100
            return .init(x: x, y: sin(x))
        })
        let plot = try #require(ChatFunctionPlot(chart: chart, visibleIndices: Array(chart.points.indices)))
        let origin = Viewport(plot: plot, box: box, zoom: 1, pan: .zero)
        let peak = CGPoint(x: Double.pi / 2, y: 1)
        #expect(origin.nearest(in: plot, to: origin.screen(origin.project(peak))) == 150)
        let zoomed = Viewport(plot: plot, box: box, zoom: 4, pan: .zero)
        #expect(zoomed.nearest(in: plot, to: zoomed.screen(zoomed.project(peak))) == nil)
        let shift = CGSize(width: 34, height: -17)
        let moved = Viewport(plot: plot, box: box, zoom: 4, pan: zoomed.dragged(by: shift))
        let point = moved.screen(moved.project(.zero))
        #expect(abs(point.x - (box.midX + 34)) < 0.001)
        #expect(abs(point.y - (box.midY - 17)) < 0.001)
        #expect(moved.nearest(in: plot, to: point) == 100)
        let restored = Viewport(plot: plot, box: box, zoom: 1, pan: .zero)
        #expect(restored.x == origin.x && restored.y == origin.y)
    }

    @Test func noConnectionsAcrossGapsOrSeries() throws {
        let points: [ChatChart.Point] = [
            .init(series: "A", x: -2, y: -0.5), .init(series: "B", x: 2, y: 3),
            .init(series: "A", x: -1, y: -1), .init(series: "B", x: 3, y: 4),
            .init(series: "A", x: 1, y: 1, move: true), .init(series: "A", x: 2, y: 0.5)
        ]
        let chart = try ChatChart(kind: .function, title: "1/x", sample: true, points: points)
        let plot = try #require(ChatFunctionPlot(chart: chart, visibleIndices: Array(points.indices)))
        #expect(plot.series[0].map(\.startsRun) == [true, false, true, false])
        #expect(plot.breakCount == 1)
        #expect(plot.series[1].map(\.startsRun) == [true, false])
        let filtered = try #require(ChatFunctionPlot(chart: chart, visibleIndices: [1, 3]))
        #expect(filtered.series[0].isEmpty)
        #expect(plot.sampledX == -2...3)
        #expect(filtered.sampledX == 2...3)
        #expect(filtered.sampledY == 3...4)
        let view = Viewport(plot: filtered, box: box, zoom: 1, pan: .zero)
        #expect(view.nearest(in: filtered, to: view.screen(view.project(CGPoint(x: 3, y: 4)))) == 3)
        let skipped = try #require(ChatFunctionPlot(chart: chart, visibleIndices: [2, 5]))
        #expect(skipped.series[0].map(\.startsRun) == [true, true])
        #expect(ChatFunctionPlot(chart: chart, visibleIndices: []) == nil)
    }

    @Test func circleIsRoundAndPreservesInputDirection() throws {
        let chart = try ChatChart(kind: .parametric, title: "圆", sample: true, points: (0...64).map { i in
            let t = Double(i) * .pi / 32
            return .init(x: cos(t), y: sin(t))
        })
        let plot = try #require(ChatFunctionPlot(chart: chart, visibleIndices: Array(chart.points.indices)))
        #expect(plot.series[0].map(\.index) == Array(0...64))
        #expect(plot.sampledX == -1...1 && plot.sampledY == -1...1)
        for bounds in [box, CGRect(x: 0, y: 0, width: 110, height: 380)] {
            let view = Viewport(plot: plot, box: bounds, zoom: 1, pan: .zero)
            let east = view.screen(view.project(CGPoint(x: 1, y: 0)))
            let north = view.screen(view.project(CGPoint(x: 0, y: 1)))
            #expect(abs((east.x - bounds.midX) - (bounds.midY - north.y)) < 0.001)
            #expect(view.nearest(in: plot, to: north) == 16)
            #expect(view.nearest(in: plot, to: CGPoint(x: bounds.midX, y: bounds.midY)) == nil)
        }
    }

    @Test func finiteRangesForSingletonLargeOffsetAndMaximumSamples() throws {
        let high = 1e12
        let singleton = [ChatChart.Point(x: high, y: -high)]
        let tiny = [ChatChart.Point(x: high.nextDown, y: 0), .init(x: high, y: 1e-308)]
        let full = (0..<ChatChart.maxPoints).map { ChatChart.Point(x: Double($0), y: 1) }
        for points in [singleton, tiny, full] {
            let chart = try ChatChart(kind: .function, title: "Limit", points: points)
            let plot = try #require(ChatFunctionPlot(chart: chart, visibleIndices: Array(points.indices)))
            let view = Viewport(plot: plot, box: box, zoom: 100, pan: CGSize(width: -500, height: 500))
            #expect(view.zoom == 8)
            #expect(view.x.lowerBound < view.x.upperBound && view.y.lowerBound < view.y.upperBound)
            #expect(plot.series[0].allSatisfy { sample in
                let point = view.project(sample.coordinate)
                return point.x.isFinite && point.y.isFinite
            })
        }
    }

    @Test @MainActor func nativeImageRespectsBreaksInBothAppearances() throws {
        func render(move: Bool, dark: Bool) throws -> Data {
            let chart = try ChatChart(kind: .function, title: "1/x", sample: true, points: [
                .init(x: -2, y: -0.5), .init(x: -1, y: -1),
                .init(x: 1, y: 1, move: move), .init(x: 2, y: 0.5)
            ])
            let context = ChatChartContext(chart: chart, visibleIndices: [0, 1, 2, 3], selection: .constant(nil),
                                           zoom: .constant(1), resetID: 0, isExpanded: false, language: dark ? .simplifiedChinese : .english)
            let chartView = ChatFunctionChart(context: context)
                .frame(width: dark ? 245 : 650)
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.desktopTypography, DesktopTypography(ui: dark ? 20 : 13))
            let image = try #require(ImageRenderer(content: chartView).cgImage)
            let region = CGRect(x: image.width / 2, y: 60, width: 70, height: 110)
            let crop = try #require(image.cropping(to: region))
            return try #require(NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:]))
        }
        for dark in [false, true] {
            let broken = try render(move: true, dark: dark)
            let connected = try render(move: false, dark: dark)
            #expect(broken != connected)
        }
    }
}
