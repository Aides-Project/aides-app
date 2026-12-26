import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

struct ChatBarChartTests {
    private let box = CGRect(x: 50, y: 10, width: 450, height: 220)
    private let long = "交通与跨城市公共交通通勤费用及其他临时交通支出"

    private func spending(_ kind: ChatChart.Kind, visible: [Int]? = nil) throws -> ChatBarPlot {
        let chart = try ChatChart(kind: kind, title: "Quarterly spend", unit: "CNY", points: [
            .init(label: "Mar", series: long, y: 20), .init(label: "Jan", series: long, y: 40),
            .init(label: "Feb", series: long, y: 0), .init(label: "Jan", series: "Food", y: 30),
            .init(label: "Feb", series: "Food", y: -6), .init(label: "Mar", series: "Food", y: 10),
            .init(label: "Feb", series: "Rebate", y: -4), .init(label: "Mar", series: "Rebate", y: -20)
        ])
        return try #require(ChatBarPlot(chart: chart, visibleIndices: visible ?? Array(chart.points.indices)))
    }

    @Test func signedStacksPreserveOrderAndRecomputeWhenFiltered() throws {
        let plot = try spending(.stackedBar)
        #expect(plot.groups.map(\.label) == ["Mar", "Jan", "Feb"])
        #expect(plot.groups.map(\.total) == [10, 70, -10])
        #expect(plot.groups[0].bars.map(\.start) == [0, 20, 0])
        #expect(plot.groups[2].bars.map(\.end) == [0, -6, -10])
        #expect(plot.range == -20...70)
        #expect(plot.order == [0, 5, 7, 1, 3, 2, 4, 6])
        let filtered = try spending(.stackedBar, visible: [3, 4, 5])
        #expect(filtered.groups.map(\.total) == [10, 30, -6])
        #expect(filtered.groups[0].bars.first?.series == 1)
        #expect(filtered.next(after: nil, forward: true) == 5)
        #expect(filtered.next(after: 5, forward: true) == 3)
        #expect(filtered.next(after: 3, forward: false) == 5)
    }

    @Test func signedBarsPreserveSourceRowsAndZeroAxisAfterZoomAndPan() throws {
        for kind in [ChatChart.Kind.bar, .horizontalBar, .stackedBar] {
            let plot = try spending(kind)
            let view = ChatBarPlot.Viewport(plot: plot, box: box, zoom: 1, offset: 0)
            let zoom = ChatBarPlot.Viewport(plot: plot, box: box, zoom: 4, offset: 0)
            #expect(zoom.visible == 0..<1)
            #expect(zoom.revealing(2) == 2)
            #expect(zoom.dragged(by: CGSize(width: -450, height: -220)) == 1)
            #expect(zoom.coordinate(0) == view.coordinate(0))
            let zero = view.coordinate(0)
            for (group, bucket) in plot.groups.enumerated() {
                for (slot, bar) in bucket.bars.enumerated() where bar.value != 0 {
                    let rect = view.rect(group: group, slot: slot)
                    #expect(view.hit(CGPoint(x: rect.midX, y: rect.midY)) == bar.index)
                    let positive = kind == .horizontalBar ? rect.midX > zero : rect.midY < zero
                    #expect(positive == (bar.value > 0))
                }
            }
            #expect(view.hit(.zero) == nil)
        }
    }

    @Test func duplicatesZeroTinyRefundsAndMaximumData() throws {
        let entries = [1e12, 0.01, -1e12].map { ChatChart.Point(label: long, y: $0) }
        let chart = try ChatChart(kind: .stackedBar, title: "退款", points: entries)
        let duplicates = try #require(ChatBarPlot(chart: chart, visibleIndices: [0, 1, 2]))
        #expect(duplicates.order == [0, 1, 2])
        #expect(duplicates.groups[0].total == 0.01)
        #expect(ChatBarPlot(chart: chart, visibleIndices: []) == nil)
        #expect(ChatBarPlot(chart: chart, visibleIndices: [3]) == nil)
        let points = (0..<ChatChart.maxPoints).map { ChatChart.Point(label: "\($0)", y: 0) }
        let zeros = try ChatChart(kind: .bar, title: "Zero", points: points)
        let plot = try #require(ChatBarPlot(chart: zeros, visibleIndices: Array(points.indices)))
        #expect(plot.groups.count == 4096)
        let view = ChatBarPlot.Viewport(plot: plot, box: box, zoom: 8, offset: 5000)
        #expect(view.visible == 3584..<4096)
        #expect(view.coordinate(0) == box.midY)
        #expect(view.hit(CGPoint(x: view.center(4000), y: box.midY)) == 4000)
    }
}
