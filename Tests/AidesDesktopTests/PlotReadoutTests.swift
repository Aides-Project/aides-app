import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

struct PlotReadoutTests {
    @Test @MainActor func pointAndSeriesRemainDistinguishableInBothLanguages() throws {
        let chart = try ChatChart(kind: .scatter, title: "Torque", xLabel: "X", yLabel: "N · m",
                                  points: [.init(label: "A", series: "One", x: 0, y: 2)])
        for zh in [true, false] {
            let context = ChatChartContext(chart: chart, visibleIndices: [0], selection: .constant(0),
                                           zoom: .constant(1), resetID: 0, isExpanded: false, language: zh ? .simplifiedChinese : .english)
            #expect(context.pointName(nil, series: "One") == "One")
            #expect(context.pointName("A", series: "A") == "A")
            #expect(context.pointName("A", series: "One") == (zh ? "A（One）" : "A (One)"))
            #expect(context.axes == (zh ? "X，y (N · m)" : "X, y (N · m)"))
        }
    }
}
