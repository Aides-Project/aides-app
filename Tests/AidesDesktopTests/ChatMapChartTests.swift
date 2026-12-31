import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

struct ChatMapChartTests {
    private let box = CGRect(x: 0, y: 0, width: 600, height: 210)

    private func trip(_ kind: ChatChart.Kind = .route) throws -> ChatChart {
        try ChatChart(kind: kind, title: "Island stops", sample: true, points: [
            .init(label: "Park", series: "A", latitude: 20, longitude: 178),
            .init(label: "West", series: "B", latitude: 10, longitude: 179),
            .init(label: "Museum", series: "A", latitude: 19, longitude: 179),
            .init(label: "East", series: "B", latitude: 10, longitude: -179),
            .init(label: "West again", series: "B", latitude: 10, longitude: 179)
        ])
    }

    @Test func antimeridianSeriesAndSelectionUseOriginalRows() throws {
        let chart = try trip()
        let plot = try #require(ChatMapPlot(chart: chart, visibleIndices: [1, 3, 4]))
        #expect(plot.span.width == 2)
        #expect(plot.groups.map { $0.map(\.index) } == [[], [1, 3, 4]])
        let view = ChatMapPlot.Viewport(plot: plot, box: box, zoom: 1, pan: .zero)
        #expect(view.position(plot.pins[0]).x < view.position(plot.pins[1]).x)
        #expect(view.nearest(view.position(plot.pins[2]), in: plot) == 1)
        #expect(view.nearest(view.position(plot.pins[1]), in: plot) == 3)
        #expect(view.nearest(CGPoint(x: 300, y: 105), in: plot) == nil)
        #expect(ChatMapPlot(chart: chart, visibleIndices: [1, 4]) == nil)
        #expect(ChatMapPlot(chart: chart, visibleIndices: []) == nil)
        #expect(ChatMapPlot(chart: chart, visibleIndices: [1, 3, 4, 5]) == nil)
    }

    @Test func splitLongLegAtSeamInBothDirections() throws {
        let chart = try ChatChart(kind: .route, title: "Around the world", points: [
            .init(label: "A", latitude: -20, longitude: -120),
            .init(label: "B", latitude: 20, longitude: 120),
            .init(label: "C", latitude: 0, longitude: 0)
        ])
        let plot = try #require(ChatMapPlot(chart: chart, visibleIndices: [0, 1, 2]))
        for (start, end) in [(0, 1), (1, 0)] {
            let legs = plot.segments(from: plot.pins[start], to: plot.pins[end])
            try #require(legs.count == 2)
            #expect(abs(legs[0].1.x - legs[1].0.x) == 360)
            #expect(legs[0].1.y == 0 && legs[1].0.y == 0)
        }
        #expect(plot.segments(from: plot.pins[1], to: plot.pins[2]).count == 1)
    }

    @Test func polarSingletonAndZoomPanReset() throws {
        let polar = try ChatChart(kind: .map, title: "Pole", points: [
            .init(label: "North", latitude: 90, longitude: 180)
        ])
        let singleton = try #require(ChatMapPlot(chart: polar, visibleIndices: [0]))
        let single = ChatMapPlot.Viewport(plot: singleton, box: box, zoom: 1, pan: .zero)
        #expect(single.position(singleton.pins[0]) == CGPoint(x: box.midX, y: box.midY))
        let plot = try #require(ChatMapPlot(chart: trip(.map), visibleIndices: [1, 3, 4]))
        let base = ChatMapPlot.Viewport(plot: plot, box: box, zoom: 12, pan: .zero)
        #expect(base.zoom == 8)
        #expect(base.nearest(base.position(plot.pins[0]), in: plot) == nil)
        let pan = base.dragged(CGSize(width: 100_000, height: 0), plot: plot)
        let moved = ChatMapPlot.Viewport(plot: plot, box: box, zoom: 8, pan: pan)
        #expect(moved.nearest(CGPoint(x: box.midX, y: box.midY), in: plot) == 1)
        let reset = ChatMapPlot.Viewport(plot: plot, box: box, zoom: 0.1, pan: .zero)
        #expect(reset.zoom == 1)
        #expect(reset.nearest(reset.position(plot.pins[1]), in: plot) == 3)
    }

    @Test func rejectMissingAndOutOfBoundsCoordinates() {
        for point in [ChatChart.Point(label: "Z", latitude: 0), .init(label: "Z", latitude: 91, longitude: -90),
                      .init(label: "Z", latitude: 0, longitude: -181),
                      .init(label: "Z", latitude: .nan, longitude: 0)] {
            #expect(throws: (any Error).self) {
                try ChatChart(kind: .map, title: "Places", points: [point])
            }
        }
    }

    @Test @MainActor func actualOfflineMapAndRoutePixelsDiffer() throws {
        for dark in [true, false] {
            func pixels(_ kind: ChatChart.Kind) throws -> Data {
                let chart = try trip(kind)
                let context = ChatChartContext(chart: chart, visibleIndices: [1, 3, 4],
                                               selection: .constant(nil), zoom: .constant(1), resetID: 0,
                                               isExpanded: false, language: dark ? .simplifiedChinese : .english)
                let graphic = ChatMapChart(context: context).frame(width: dark ? 250 : 600)
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .environment(\.desktopTypography, DesktopTypography(ui: dark ? 20 : 13))
                let image = try #require(ImageRenderer(content: graphic).cgImage)
                let y = dark ? 160 : 105
                let crop = try #require(image.cropping(to: CGRect(x: image.width / 2 - 10, y: y - 5, width: 20, height: 10)))
                return try #require(NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:]))
            }
            let dots = try pixels(.map)
            let route = try pixels(.route)
            #expect(dots != route)
        }
    }

    @Test @MainActor func largestRouteRendersSynchronously() throws {
        let points = (0..<ChatChart.maxPoints).map { i in
            ChatChart.Point(label: "P\(i)", latitude: sin(Double(i) / 100), longitude: Double(i) * 0.001)
        }
        let chart = try ChatChart(kind: .route, title: "Many points", sample: true, points: points)
        let context = ChatChartContext(chart: chart, visibleIndices: Array(points.indices),
                                       selection: .constant(2590), zoom: .constant(1), resetID: 0,
                                       isExpanded: false, language: .english)
        let image = ImageRenderer(content: ChatMapChart(context: context).frame(width: 480)).cgImage
        #expect(image?.width == 480)
    }

    @MainActor @Observable fileprivate final class Selection {
        var value: Int?
    }

    private struct FilteredMap: View {
        let chart: ChatChart
        @Bindable var selection: Selection

        var body: some View {
            let context = ChatChartContext(chart: chart, visibleIndices: [1, 3, 4], selection: $selection.value,
                                           zoom: .constant(1), resetID: 0, isExpanded: false, language: .english)
            ChatMapChart(context: context).frame(width: 600)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MAP_WINDOW"] == "1"))
    @MainActor func isolatedWindowArrowsStepThroughCoincidentStops() async throws {
        _ = NSApplication.shared
        let selection = Selection()
        let host = NSHostingView(rootView: FilteredMap(chart: try trip(), selection: selection))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        window.makeFirstResponder(host)
        for expected in [1, 3, 4] {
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
