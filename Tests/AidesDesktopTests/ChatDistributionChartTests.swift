import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

struct ChatDistributionChartTests {
    typealias Viewport = ChatDistributionPlot.Viewport
    let frame = CGRect(x: 42, y: 5, width: 380, height: 220)

    func make(_ kind: ChatChart.Kind, values: [Double], subset: [Int]? = nil,
              grouped: Bool = false) throws -> ChatDistributionPlot {
        let points = values.enumerated().map { index, value in
            ChatChart.Point(series: grouped && index.isMultiple(of: 2) ? "A" : nil,
                            x: kind == .scatter ? Double(index) : nil, y: value)
        }
        let chart = try ChatChart(kind: kind, title: "Duration", unit: "min", sample: true, points: points)
        return try #require(ChatDistributionPlot(chart: chart, visibleIndices: subset ?? Array(points.indices)))
    }

    @Test func equalWidthBinsIncludeLeftEdgesAndFinalMaximum() throws {
        let plot = try make(.histogram, values: [8, 0, 2, 4, 6, 2, 2.0.nextDown, 6], grouped: true)
        #expect(plot.bins.map(\.lower) == [0, 2, 4, 6])
        #expect(plot.bins.map(\.count) == [2, 2, 1, 3])
        #expect(plot.bins.map(\.closed) == [false, false, false, true])
        #expect(plot.bin(for: 0)?.0.upper == 8)
        #expect(plot.bin(for: 6)?.0.lower == 0)
        #expect(plot.bin(for: 5)?.1.rows == [5])
        #expect(plot.y == 0...3)
        let view = Viewport(plot: plot, box: frame, zoom: 1, pan: .zero)
        for bin in plot.bins {
            for part in bin.segments {
                let rect = view.rect(bin, part)
                #expect(view.hit(CGPoint(x: rect.midX, y: rect.midY)) == part.rows.first)
            }
        }
        let filtered = try make(.histogram, values: [8, 0, 2, 4], subset: [1, 3], grouped: true)
        #expect(filtered.bins.map(\.lower) == [0, 2])
        #expect(filtered.samples.map(\.series) == [1, 1])
        #expect(filtered.next(after: 1, forward: true) == 3)
    }

    @Test func inclusiveQuartilesObservedWhiskersAndStrictOutliers() throws {
        let plot = try make(.boxPlot, values: [12, 10, 11, 13, 14, 15, 16, 40])
        let box = try #require(plot.boxes.first)
        #expect([box.lower, box.q1, box.median, box.q3, box.upper] == [10, 11.75, 13.5, 15.25, 16])
        #expect(box.outliers.map(\.index) == [7])
        let view = Viewport(plot: plot, box: frame, zoom: 1, pan: .zero)
        #expect(view.hit(CGPoint(x: view.px(40), y: frame.midY)) == 7)
        let fence = try make(.boxPlot, values: [-3, 0, 1, 2, 5])
        #expect(fence.boxes.first?.outliers.isEmpty == true)
        let grouped = try make(.boxPlot, values: [2, 100, 2, 200, 2, 300, 2, 400, 8], grouped: true)
        #expect(grouped.boxes.map(\.median) == [2, 250])
        #expect(grouped.boxes.first?.outliers.map(\.index) == [8])
    }

    @Test func scatterZoomPanAndHitTestKeepOriginalIndices() throws {
        let plot = try make(.scatter, values: [-2, 1, 3, 3, 4, 7], subset: [1, 3, 5], grouped: true)
        let view = Viewport(plot: plot, box: frame, zoom: 4, pan: .zero)
        let location = view.location(plot.samples[2])
        #expect(view.hit(location) == nil)
        let pan = view.dragged(by: CGSize(width: frame.midX - location.x, height: frame.midY - location.y))
        let moved = Viewport(plot: plot, box: frame, zoom: 4, pan: pan)
        #expect(moved.hit(moved.location(plot.samples[2])) == 5)
        #expect(plot.next(after: 5, forward: false) == 3)
        #expect(plot.next(after: nil, forward: false) == 5)
        #expect(plot.next(after: nil, forward: true) == 1)
        let reset = Viewport(plot: plot, box: frame, zoom: 1, pan: pan)
        #expect(reset.hit(reset.location(plot.samples[0])) == 1)
    }

    @Test func repeatedTinyAndLargeValuesAndInvalidInput() throws {
        let max = 1e12
        for values in [[1], [max.nextDown, max], [0, Double.leastNonzeroMagnitude],
                       Array(repeating: 4, count: ChatChart.maxPoints)] {
            let plot = try make(.histogram, values: values)
            #expect(plot.bins.map(\.count).reduce(0, +) == values.count)
            let view = Viewport(plot: plot, box: frame, zoom: 8, pan: .zero)
            #expect(view.px(values[0]).isFinite)
            if values.first == values.last {
                #expect(plot.bins.count == 1)
                #expect(view.hit(CGPoint(x: frame.midX, y: frame.midY)) == 0)
            }
        }
        let chart = try ChatChart(kind: .histogram, title: "A", points: [.init(y: 0)])
        for indices in [[], [0, 0], [-1], [1]] {
            #expect(ChatDistributionPlot(chart: chart, visibleIndices: indices) == nil)
        }
        #expect(throws: (any Error).self) { try ChatChart(kind: .scatter, title: "No x", points: [.init(y: 0)]) }
    }
}

extension ChatDistributionChartTests {
    @Test @MainActor func nativeSelectionChangesTheMarksInLightAndDarkMode() throws {
        for kind in [ChatChart.Kind.histogram, .scatter, .boxPlot] {
            let values: [Double] = [4, 6, 7, 9, 9, 10, 12, 15, 8, 12, 5, 15, 23, 18, 24, 23, 24, 25, 26, 30, 32, 30, 27, 34, 39, 51]
            let points = values.enumerated().map { i, value in
                ChatChart.Point(series: i < 12 ? "A" : "B", x: kind == .scatter ? Double(i) : nil, y: value)
            }
            let chart = try ChatChart(kind: kind, title: "Duration", unit: "min", sample: true, points: points)
            for dark in [false, true] {
                func pixels(_ selected: Int?) throws -> Data {
                    let context = ChatChartContext(chart: chart, visibleIndices: Array(points.indices),
                        selection: .constant(selected), zoom: .constant(1), resetID: 0, isExpanded: false, language: dark ? .simplifiedChinese : .english)
                    let content = ChatDistributionChart(context: context)
                        .frame(width: dark ? 245 : 560)
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .environment(\.desktopTypography, DesktopTypography(ui: dark ? 20 : 13))
                    let image = try #require(ImageRenderer(content: content).cgImage)
                    // Exclude the changing text below the chart.
                    let region = CGRect(x: image.width / 2, y: 0, width: image.width / 2,
                                        height: image.height - (dark ? 85 : 60))
                    let crop = try #require(image.cropping(to: region))
                    return try #require(NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:]))
                }
                let unselected = try pixels(nil)
                let selected = try pixels(25)
                #expect(selected != unselected)
            }
        }
    }
}
