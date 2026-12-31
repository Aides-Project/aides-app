import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

struct ChatBarChartTests {
    private let box = CGRect(x: 50, y: 10, width: 450, height: 220)
    private let long = "交通与跨城市公共交通通勤费用及其他临时交通支出"

    @Test func peaksFollowTheOriginalRowsRatherThanTheZeroAxisOrViewport() throws {
        for kind in [ChatChart.Kind.bar, .horizontalBar] {
            func bars(_ values: [Double]) throws -> ChatBarPlot {
                let points = values.enumerated().map { ChatChart.Point(label: String($0.offset), y: $0.element) }
                let chart = try ChatChart(kind: kind, title: "Reading", points: points)
                return try #require(ChatBarPlot(chart: chart, visibleIndices: Array(values.indices)))
            }
            for (values, expected) in [([25.0, 40, 55, 20, 30, 65, 45], [5]),
                                       ([25.0, 40, 55, 20, 30, 5, 45], [2]),
                                       ([-8.0, -2, -10, -2], [1, 3]),
                                       ([-8.0, 0, -2], [1])] {
                let plot = try bars(values)
                #expect(plot.groups.flatMap(\.bars).filter(plot.isPeak).map(\.index) == expected)
                let view = ChatBarPlot.Viewport(plot: plot, box: box, zoom: 8, offset: 0)
                #expect(view.visible == 0..<1)
                #expect(!plot.isPeak(plot.groups[0].bars[0]))
            }
            let filtered = try spending(kind, visible: [3, 4, 5])
            #expect(!filtered.groups.flatMap(\.bars).contains(where: filtered.isPeak))
        }
    }

    @Test func valueLabelsFitTheirOwnColumnAndLeaveRoomAtScrolledEdges() throws {
        let points = [25.0, 40, 55, 20, 30, 65, 45].enumerated().map {
            ChatChart.Point(label: String($0.offset), y: $0.element)
        }
        let chart = try ChatChart(kind: .bar, title: "Reading", points: points)
        let plot = try #require(ChatBarPlot(chart: chart, visibleIndices: Array(points.indices)))
        #expect(plot.simpleColumns)
        let view = ChatBarPlot.Viewport(plot: plot, box: box, zoom: 1, offset: 0)
        for i in view.visible {
            #expect(view.labelSpace(group: i, slot: 0) >= 40)
            #expect(view.rect(group: i, slot: 0).width == 40)
        }
        let zoom = ChatBarPlot.Viewport(plot: plot, box: box, zoom: 2, offset: 0.5)
        #expect(zoom.labelSpace(group: 0, slot: 0) == 0)
        #expect(zoom.labelSpace(group: 1, slot: 0) > view.labelSpace(group: 1, slot: 0))
        let tiny = ChatBarPlot.Viewport(plot: plot, box: CGRect(x: 0, y: 0, width: 90, height: 90), zoom: 1, offset: 0)
        #expect(tiny.labelSpace(group: 2, slot: 0) < 10)
    }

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

    @MainActor @Test func renderSignedBarsWithNarrowAndExpandedTypography() throws {
        for kind in [ChatChart.Kind.bar, .horizontalBar, .stackedBar] {
            let chart = try ChatChart(kind: kind, title: "三个月支出", points: [
                .init(label: long, series: "A", y: 42), .init(label: long, series: "B", y: -21),
                .init(label: "Jan", series: "B", y: 9)
            ])
            for dark in [false, true] {
                func pixels(_ selection: Int?) throws -> Data {
                    let context = ChatChartContext(chart: chart, visibleIndices: [0, 1, 2],
                                                   selection: .constant(selection), zoom: .constant(1),
                                                   resetID: 0, isExpanded: !dark, language: dark ? .simplifiedChinese : .english)
                    let view = ChatBarChart(context: context)
                        .frame(width: dark ? 250 : 780)
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .environment(\.desktopTypography, DesktopTypography(ui: dark ? 20 : 13))
                    let image = try #require(ImageRenderer(content: view).cgImage)
                    // Compare only marks, excluding the changing selection readout.
                    let crop = try #require(image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: 295)))
                    return try #require(NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:]))
                }
                let initial = try pixels(nil), selected = try pixels(1)
                #expect(initial != selected)
            }
        }
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TABLE_WINDOW"] == "1"))
    func nativeArrowKeysSelectUnfilteredRowNumbers() async throws {
        _ = NSApplication.shared
        let chart = try ChatChart(kind: .bar, title: "Spending", points: [
            .init(label: "Mar", series: "A", y: 2), .init(label: "Jan", series: "B", y: 3),
            .init(label: "Mar", series: "B", y: 4)
        ])
        final class Selection { var index: Int? }
        struct Host: View {
            let chart: ChatChart
            let selection: Selection
            @SwiftUI.State var index: Int?
            var body: some View {
                let context = ChatChartContext(chart: chart, visibleIndices: [1, 2], selection: $index,
                                               zoom: .constant(1), resetID: 0, isExpanded: false, language: .english)
                ChatBarChart(context: context)
                    .frame(width: 600)
                    .onChange(of: index) { selection.index = index }
            }
        }
        let selection = Selection()
        let host = NSHostingView(rootView: Host(chart: chart, selection: selection))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.alphaValue = 0
        window.contentView = host
        window.center()
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        func advance() async throws {
            for kind in [NSEvent.EventType.keyDown, .keyUp] {
                let arrow = try #require(NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: "\u{f703}", charactersIgnoringModifiers: "\u{f703}", isARepeat: false, keyCode: 124))
                window.sendEvent(arrow)
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        try await advance()
        #expect(selection.index == 2)
        try await advance()
        #expect(selection.index == 1)
    }
}
