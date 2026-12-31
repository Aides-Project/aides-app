import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatShareChartTests {
    private let size = CGSize(width: 200, height: 200)

    private func spending(_ kind: ChatChart.Kind, _ values: [Double]) throws -> ChatChart {
        try ChatChart(kind: kind, title: "Spending", unit: "CNY", sample: true,
                      points: values.enumerated().map { .init(label: $0.offset == 1 ? "Other" : "Transit", y: $0.element) })
    }

    @Test func sectorBoundariesAndTableUseSourceOffsets() throws {
        for kind in [ChatChart.Kind.pie, .donut] {
            let chart = try spending(kind, [50, 0, 25, 25])
            let indices = Array(chart.points.indices)
            let plot = try #require(ChatSharePlot(chart: chart, visibleIndices: indices))
            #expect(plot.total == 100)
            #expect(plot.fallback == nil)
            #expect(plot.rows.map(\.turns) == [0..<0.5, 0.5..<0.5, 0.5..<0.75, 0.75..<1])
            #expect(plot.hit(.init(x: 100, y: 10), size: size) == 0)
            #expect(plot.hit(.init(x: 100, y: 190), size: size) == 2)
            #expect(plot.hit(.init(x: 10, y: 100), size: size) == 3)
            #expect(plot.hit(.init(x: 10, y: 10), size: size) == nil)
            #expect(plot.hit(.init(x: 100, y: 90), size: size) == (kind == .pie ? 0 : nil))
            #expect(plot.adjacent(to: 0, forward: true) == 1)
            #expect(plot.adjacent(to: 0, forward: false) == 3)
            let data = ChatChartData(chart: chart, sha256: "")
            let table = try #require(data.table(indices: indices, language: .english))
            for row in plot.rows {
                #expect(table.rows[row.id] == [.number(Double(row.id + 1)), .string(row.label), .number(row.value)])
            }
            let subset = try #require(ChatSharePlot(chart: chart, visibleIndices: [1, 3]))
            #expect(subset.hit(.init(x: 100, y: 10), size: size) == 3)
            #expect(subset.adjacent(to: 3, forward: true) == 1)
        }
    }

    @Test func incompatibleValuesDoNotManufactureShares() throws {
        let zero = try spending(.pie, [0, 0, 0])
        let empty = try #require(ChatSharePlot(chart: zero, visibleIndices: [0, 1, 2]))
        #expect(empty.fallback == .zero)
        #expect(empty.rows.allSatisfy { $0.turns.isEmpty })
        let negative = try spending(.donut, [1e12, 0.000001, -1e12])
        let signed = try #require(ChatSharePlot(chart: negative, visibleIndices: [0, 1, 2]))
        #expect(signed.fallback == .negative)
        #expect(signed.total == 0.000001)
        #expect(signed.rows.last?.value == -1e12)
        #expect(signed.hit(.init(x: 100, y: 10), size: size) == nil)
        #expect(ChatSharePlot(chart: negative, visibleIndices: []) == nil)
        #expect(ChatSharePlot(chart: negative, visibleIndices: [-1]) == nil)
    }

    @Test func denseViewRetainsEveryRow() throws {
        let chart = try spending(.pie, Array(repeating: 1, count: ChatChart.maxPoints))
        let plot = try #require(ChatSharePlot(chart: chart, visibleIndices: Array(chart.points.indices)))
        #expect(plot.fallback == .crowded)
        #expect(plot.total == Double(ChatChart.maxPoints))
        #expect(plot.hit(.init(x: 199.999, y: 20), size: size) == ChatChart.maxPoints - 1)
        #expect(plot.adjacent(to: ChatChart.maxPoints - 1, forward: true) == 0)
    }

    @Test func synchronousRenderingWithNoWindow() throws {
        for kind in [ChatChart.Kind.pie, .donut] {
            for values in [[100.0], [50, 25, 25, 0], [0, 0], [-5, 5], Array(repeating: 1, count: ChatChart.maxPoints)] {
                let chart = try spending(kind, values)
                let context = ChatChartContext(chart: chart, visibleIndices: Array(values.indices),
                                               selection: .constant(0), zoom: .constant(1),
                                               resetID: 0, isExpanded: false, language: kind == .donut ? .simplifiedChinese : .english)
                let graphic = ChatShareChart(context: context).frame(width: 250)
                    .environment(\.desktopTypography, DesktopTypography(ui: 20))
                    .environment(\.colorScheme, kind == .donut ? .dark : .light)
                let image = try #require(ImageRenderer(content: graphic).cgImage)
                #expect(image.width == 250)
                #expect((40...800).contains(image.height))
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TABLE_WINDOW"] == "1"))
    func nativeDonutClickAndArrowKeys() async throws {
        _ = NSApplication.shared
        let chart = try spending(.donut, [50, 0, 25, 25])
        let selection = Selection()
        let host = ShareTestHost(rootView: MountedChart(chart: chart, selection: selection)
            .frame(width: 600, height: 300, alignment: .topLeading)
            .environment(\.desktopTypography, DesktopTypography(ui: 13)))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        func click(_ point: CGPoint) async throws {
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await click(.init(x: 160, y: 209))
        #expect(selection.value == 0)
        let arrow = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: arrow, charactersIgnoringModifiers: arrow, isARepeat: false, keyCode: 124))
        window.sendEvent(key)
        try await Task.sleep(for: .milliseconds(100))
        #expect(selection.value == 1)
        try await click(.init(x: 40, y: 160))
        #expect(selection.value == 2)
        try await click(.init(x: 91, y: 209))
        #expect(selection.value == nil)
        try await click(.init(x: 255, y: 151))
        #expect(selection.value == 3)
    }

    @Observable fileprivate final class Selection { var value: Int? }

    private struct MountedChart: View {
        let chart: ChatChart
        let selection: Selection

        var body: some View {
            let selected = selection.value
            let binding = Binding<Int?>(get: { selected }, set: { selection.value = $0 })
            let context = ChatChartContext(chart: chart, visibleIndices: [0, 1, 2, 3], selection: binding,
                                           zoom: .constant(1), resetID: 0, isExpanded: false, language: .english)
            ChatShareChart(context: context)
        }
    }
}

// The isolated fixture stays behind the user's windows and never becomes active.
private final class ShareTestHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
