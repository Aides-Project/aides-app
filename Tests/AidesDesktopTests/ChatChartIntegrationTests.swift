import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Exercise each registered kind through the same panel and full-range PNG
/// dispatch as a real reply. Identical fixtures catch missing mark branches.
struct ChatChartIntegrationTests {
    func fixture(_ kind: ChatChart.Kind) throws -> ChatChartData {
        let points: [ChatChart.Point]
        switch kind {
        case .line, .area, .bar, .horizontalBar, .stackedBar:
            points = [
                .init(label: "2026-01", series: "A", y: 1), .init(label: "2026-01", series: "B", y: 4),
                .init(label: "2026-02", series: "A", y: 8), .init(label: "2026-02", series: "B", y: -1),
                .init(label: "2026-03", series: "A", y: 5), .init(label: "2026-03", series: "B", y: 2)
            ]
        case .pie, .donut:
            points = [.init(label: "A", y: 12), .init(label: "B", y: 9), .init(label: "C", y: 3)]
        case .histogram, .boxPlot:
            points = [2, 3, 6, 5, 10, 2, 21].map { .init(y: $0) }
        case .scatter, .function, .parametric:
            points = [.init(x: -2, y: 1), .init(x: -1, y: 0), .init(x: 0, y: 1), .init(x: 1, y: 4)]
        case .timeline, .gantt:
            points = [
                .init(label: "A", start: "2026-01-10T08:00Z", end: "2026-01-10T16:00Z"),
                .init(label: "B", start: "2026-01-10T14:00Z", end: "2026-01-11T04:00Z")
            ]
        case .calendarHeatmap:
            points = [.init(start: "2026-01-10T08:00Z", y: 4), .init(start: "2026-01-13T08:00Z", y: 9)]
        case .map, .route:
            points = [.init(label: "A", latitude: 10, longitude: 179),
                      .init(label: "B", latitude: 11, longitude: -179)]
        }
        let chart = try ChatChart(kind: kind, title: "Example", sample: true, points: points)
        return ChatChartData(chart: chart, sha256: "")
    }

    @Test @MainActor func nativeMarksInEveryExport() async throws {
        var regions = Set<Data>()
        for kind in ChatChart.Kind.allCases {
            let data = try fixture(kind)
            let bytes = try #require(ChatChartGraphic.png(data: data, hidden: [], chinese: false,
                                      typography: .init(), scheme: .light, accent: .init(.blue)))
            let bitmap = try #require(NSBitmapImageRep(data: bytes)?.cgImage)
            #expect(bitmap.width == 1920)
            #expect(bitmap.height >= 450, "Missing plot area for \(kind)")
            let rows = try await data.csv(Array(data.chart.points.indices), chinese: false)
            #expect(String(decoding: rows, as: UTF8.self).split(separator: "\r\n").count == data.chart.points.count + 1)
            regions.insert(bytes)
        }
        // Timeline and Gantt may render the same intervals identically.
        #expect(regions.count >= ChatChart.Kind.allCases.count - 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TABLE_WINDOW"] == "1"))
    @MainActor func firstClickInReadingScrollViewAndKeyboardSelection() async throws {
        _ = NSApplication.shared
        let data = try fixture(.bar)
        final class Selection { var index: Int? }
        struct Host: View {
            let data: ChatChartData
            let selection: Selection
            @SwiftUI.State private var index: Int?
            var body: some View {
                let context = ChatChartContext(chart: data.chart, visibleIndices: data.indices(hiding: []),
                                               selection: $index, zoom: .constant(1),
                                               resetID: 0, isExpanded: false, chinese: false)
                ScrollView(.horizontal) {
                    ChatChartGraphic(data: data, context: context, hidden: []) { _ in }.frame(width: 600)
                }
                .onChange(of: index) { selection.index = index }
            }
        }
        let selection = Selection()
        let view = Host(data: data, selection: selection)
            .frame(width: 600, height: 400, alignment: .top)
            .environment(\.desktopTypography, DesktopTypography(ui: 13, content: 16))
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        // Second bar in January, with the chart inside an inactive scroll view.
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: .init(x: 185, y: 190),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(selection.index == 1)
        let arrow = String(KeyEquivalent.rightArrow.character)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: arrow, charactersIgnoringModifiers: arrow, isARepeat: false, keyCode: 124))
        window.sendEvent(event)
        try await Task.sleep(for: .milliseconds(100))
        #expect(selection.index == 2)
    }

    @Test @MainActor func missingSeriesStillHasExportableRows() async throws {
        let chart = try ChatChart(kind: .line, title: "Gaps", points: [
            .init(label: "A", series: "Blank"), .init(label: "B", series: "Blank"),
            .init(label: "A", series: "Real", y: 1), .init(label: "B", series: "Real", y: 2)
        ])
        let data = ChatChartData(chart: chart, sha256: "")
        let hidden: Set<Int> = [1]
        let indices = data.indices(hiding: hidden)
        #expect(!ChatChartGraphic.canDraw(data.chart, indices: indices))
        #expect(ChatChartGraphic.png(data: data, hidden: hidden, chinese: true,
                                    typography: .init(), scheme: .dark, accent: .init(.purple)) == nil)
        let emptySeries = try await data.projectedRows(indices, chinese: true)
        #expect(emptySeries.rows.map { $0.last } == [.null, .null])
        #expect(ChatChartGraphic.canDraw(data.chart, indices: Array(chart.points.indices)))
    }
}
