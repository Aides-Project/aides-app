import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatChartZoomTests {
    private let boxes = [CGRect(x: 32, y: 16, width: 240, height: 330),
                         CGRect(x: 52, y: 12, width: 900, height: 170)]

    @Test func expandedChartsUseTheVisibleReadingWidth() {
        for width: CGFloat in [320, 600, 980] {
            let widths = ChatReadingWidths(row: width, viewport: width + 128)
            #expect(widths.content(expanded: true, fit: true) == widths.container(expanded: true))
            #expect(widths.content(expanded: false, fit: true) == width)
            #expect((widths.content(expanded: true) ?? 0) >= 960)
        }
    }

    @Test func pinsStayVisibleOnBothSidesOfTheDateLine() throws {
        let chart = try ChatChart(kind: .route, title: "Stops", sample: true, points: [
            .init(label: "A", latitude: 10, longitude: 179),
            .init(label: "B", latitude: 11, longitude: -179),
            .init(label: "C", latitude: 11.5, longitude: -178)
        ])
        let plot = try #require(ChatMapPlot(chart: chart, visibleIndices: [0, 1, 2]))
        for pin in [plot.pins[0], plot.pins[2]] {
            var pan = CGSize.zero
            for zoom in [2.0, 4, 8, 2] {
                for box in boxes {
                    let base = ChatMapPlot.Viewport(plot: plot, box: box, zoom: zoom, pan: pan)
                    pan = base.revealing(pin.index, in: plot)
                    let view = ChatMapPlot.Viewport(plot: plot, box: box, zoom: zoom, pan: pan)
                    #expect(box.insetBy(dx: 16, dy: 16).contains(view.position(pin)))
                    #expect(view.nearest(view.position(pin), in: plot) == pin.index)
                }
            }
        }
    }

    @Test func originalTrendRowsSurviveZoomAfterFiltering() throws {
        let chart = try ChatChart(kind: .line, title: "Expenses", sample: true, points: [
            .init(label: "Jan", series: "USD", y: 43), .init(label: "Jan", series: "EUR", y: 17),
            .init(label: "Feb", series: "USD"), .init(label: "Feb", series: "EUR", y: 25),
            .init(label: "Mar", series: "USD", y: 64), .init(label: "Mar", series: "EUR", y: 30)
        ])
        let plot = try ChatTrendPlot(chart: chart, visibleIndices: [1, 3, 5])
        for box in boxes {
            for sample in plot.series[1] {
                for zoom in [2.0, 8] {
                    let base = ChatTrendPlot.Viewport(plot: plot, box: box, zoom: zoom, offset: 0)
                    let view = ChatTrendPlot.Viewport(plot: plot, box: box, zoom: zoom,
                                                      offset: base.revealing(sample.index))
                    #expect(view.nearest(view.position(sample)) == sample.index)
                }
            }
        }
    }

    @Test func selectedDistributionMarkSurvivesZoom() throws {
        for kind in [ChatChart.Kind.scatter, .histogram, .boxPlot] {
            let points = [1.0, 2, 3, 4, 5, 6, 7, 8, 50].enumerated().map { i, value in
                ChatChart.Point(x: kind == .scatter ? Double(i) : nil, y: value)
            }
            let chart = try ChatChart(kind: kind, title: "Seconds", sample: true, points: points)
            let plot = try #require(ChatDistributionPlot(chart: chart, visibleIndices: Array(points.indices)))
            for box in boxes {
                for sample in [plot.samples[0], plot.samples[8]] {
                    for zoom in [2.0, 8] {
                        let base = ChatDistributionPlot.Viewport(plot: plot, box: box, zoom: zoom, pan: .zero)
                        let view = ChatDistributionPlot.Viewport(plot: plot, box: box, zoom: zoom,
                                                                pan: base.revealing(sample.index))
                        #expect(box.contains(view.location(sample)))
                        #expect(view.hit(view.location(sample)) == sample.index)
                    }
                }
            }
        }
    }

    @Test func selectedFunctionSampleSurvivesAspectChanges() throws {
        for kind in [ChatChart.Kind.function, .parametric] {
            let chart = try ChatChart(kind: kind, title: "Curve", sample: true, points: [
                .init(x: -2, y: -0.5), .init(x: -0.1, y: -10),
                .init(x: 0.1, y: 10, move: true), .init(x: 2, y: 0.5)
            ])
            let plot = try #require(ChatFunctionPlot(chart: chart, visibleIndices: [0, 1, 2, 3]))
            for sample in plot.series[0] {
                var pan = CGSize.zero
                for zoom in [2.0, 4, 8, 2] {
                    for box in boxes {
                        let base = ChatFunctionPlot.Viewport(plot: plot, box: box, zoom: zoom, pan: pan)
                        pan = base.revealing(sample.index, in: plot)
                        let view = ChatFunctionPlot.Viewport(plot: plot, box: box, zoom: zoom, pan: pan)
                        #expect(view.nearest(in: plot, to: view.screen(view.project(sample.coordinate))) == sample.index)
                    }
                }
            }
        }
    }
}
