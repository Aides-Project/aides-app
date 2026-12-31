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
        #expect(ChatChart.Kind.allCases.count == 17)
        for kind in ChatChart.Kind.allCases {
            let data = try fixture(kind)
            var filter = ChatChartFilter()
            filter.selected = data.chart.points.count - 1
            filter.zoom = 8
            for series in data.names.indices { filter.toggle(series, in: data) }
            let visible = data.indices(hiding: filter.hidden)
            #expect(!visible.isEmpty && ChatChartGraphic.canDraw(data.chart, indices: visible))
            let projected = try await data.projectedRows(visible, language: .simplifiedChinese)
            #expect(projected.rows.map { $0[0] } == visible.map { .number(Double($0 + 1)) })
            if !filter.hidden.isEmpty {
                let filtered = try await data.csv(visible, language: .simplifiedChinese)
                #expect(String(decoding: filtered, as: UTF8.self).split(separator: "\r\n").count == visible.count + 1)
                #expect(ChatChartGraphic.png(data: data, hidden: filter.hidden, language: .simplifiedChinese,
                                             typography: .init(), scheme: .dark, accent: .init(.blue)) != nil)
            }
            filter.reset()
            #expect(filter.selected == nil && filter.zoom == 1 && filter.hidden.isEmpty)
            let bytes = try #require(ChatChartGraphic.png(data: data, hidden: [], language: .english,
                                      typography: .init(), scheme: .light, accent: .init(.blue)))
            let bitmap = try #require(NSBitmapImageRep(data: bytes)?.cgImage)
            #expect(bitmap.width == 1920)
            #expect(bitmap.height >= 450, "Missing plot area for \(kind)")
            let rows = try await data.csv(Array(data.chart.points.indices), language: .english)
            #expect(String(decoding: rows, as: UTF8.self).split(separator: "\r\n").count == data.chart.points.count + 1)
            regions.insert(bytes)
        }
        // Timeline and Gantt may render the same intervals identically.
        #expect(regions.count >= ChatChart.Kind.allCases.count - 1)
    }

    private func reading(chinese: Bool) async throws -> ChatChartData {
        let labels = chinese ? ["一", "二", "三", "四", "五", "六", "日"] : ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        let points = zip(labels, [25.0, 40, 55, 20, 30, 65, 45]).map { ChatChart.Point(label: $0, y: $1) }
        let chart = try ChatChart(kind: .bar, title: chinese ? "每天的阅读时间" : "Daily reading time",
                                  unit: chinese ? "分钟" : "Minutes", points: points)
        let bytes = try JSONEncoder().encode(chart)
        let access = ArtifactAccess(workspaceID: UUID(), areaID: nil, chatID: UUID(), messageID: UUID(),
                                    reference: .init(id: UUID(), revision: 1), purpose: .display)
        let descriptor = ArtifactDescriptor(access: access, format: .chart, byteCount: bytes.count,
                                            sha256: ArtifactFormat.digest(bytes), expiresAt: nil)
        return try await ChatChartData.load(.init(descriptor: descriptor, data: bytes))
    }

    @Test func sevenDayReadingMatchesMarksRowsAndCSV() async throws {
        for chinese in [true, false] {
            let data = try await reading(chinese: chinese)
            let indices = data.indices(hiding: [])
            let plot = try #require(ChatBarPlot(chart: data.chart, visibleIndices: indices))
            let values = plot.groups.flatMap(\.bars).map(\.value)
            #expect(values == [25, 40, 55, 20, 30, 65, 45])
            #expect(values.reduce(0, +) == 280)
            #expect(values.suffix(2).reduce(0, +) == 110)
            #expect(values.map { ($0 - 40) * ($0 - 40) }.reduce(0, +) == 1600)
            let table = try await data.projectedRows(indices, language: chinese ? .simplifiedChinese : .english)
            #expect(table.rows.map { $0[2] } == values.map(ComponentJSON.number))
            let csv = try await data.csv(indices, language: chinese ? .simplifiedChinese : .english)
            let rows = String(decoding: csv, as: UTF8.self).split(separator: "\r\n")
            #expect(rows.first?.contains(chinese ? "分钟" : "Minutes") == true)
            #expect(rows.dropFirst().compactMap { $0.split(separator: ",").last.flatMap { Double($0) } } == values)
        }
    }

    @MainActor @Test func peakInkTracksChangesInTheRenderedArtifact() async throws {
        let data = try await reading(chinese: true)
        let theme = DesktopTheme.sunlitIsle
        let peak = theme.palette(dark: false).accent
        for (saturday, expected) in [(65.0, [5]), (35.0, [2]), (55.0, [2, 5])] {
            var points = data.chart.points
            points[5] = .init(label: points[5].label, y: saturday)
            let chart = try ChatChart(kind: .bar, title: data.chart.title, unit: data.chart.unit, points: points)
            let updated = ChatChartData(chart: chart, sha256: ArtifactFormat.digest(try JSONEncoder().encode(chart)))
            let bytes = try #require(ChatChartGraphic.png(data: updated, hidden: [], language: .simplifiedChinese,
                typography: .init(), scheme: .light, accent: DesktopAccent(theme: theme)))
            let bitmap = try #require(NSBitmapImageRep(data: bytes))
            // Probe the seven centers in the PNG's sRGB samples, without
            // AppKit's display-dependent NSColor conversion. Require a
            // solid vertical run taller than the label above the mark.
            try #require(bitmap.samplesPerPixel >= 3 && bitmap.bitsPerSample == 8)
            let accent = [peak.r, peak.g, peak.b].map { Int(($0 * 255).rounded()) }
            let highlighted = points.indices.filter { day in
                let fraction = (CGFloat(day) + 0.5) / CGFloat(points.count)
                let x = Int((48 + fraction * (960 - 96)) * 2)
                var run = 0
                var samples = [Int](repeating: 0, count: bitmap.samplesPerPixel)
                for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
                    bitmap.getPixel(&samples, atX: x, y: y)
                    if accent.indices.allSatisfy({ abs(samples[$0] - accent[$0]) <= 2 }) {
                        run += 1
                        if run > 12 { return true }
                    } else { run = 0 }
                }
                return false
            }
            #expect(highlighted == expected)
        }
    }

    /// Mount the actual native graphic, capturing only this synthetic NSWindow.
    /// The desktop artifact lease and permission checks are tested separately.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CHART_PREVIEWS"] != nil))
    @MainActor func nativeChartPreviews() async throws {
        _ = NSApplication.shared
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_CHART_PREVIEWS"])
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try #require(FileManager.default.contentsOfDirectory(atPath: path).isEmpty)
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                for narrow in [false, true] {
                    let data = try await reading(chinese: !narrow)
                    let suffix = narrow ? "en-320-22" : "zh-704-16"
                    let filename = "\(theme.rawValue)-\(dark ? "dark" : "light")-\(suffix).png"
                    try await capture(data, theme: theme, dark: dark, narrow: narrow,
                                      to: directory.appending(path: filename))
                }
            }
        }
        for kind in ChatChart.Kind.allCases {
            try await capture(fixture(kind), theme: .sunlitIsle, dark: false, narrow: false,
                              to: directory.appending(path: "kind-\(kind.rawValue).png"))
        }
    }

    @MainActor private func capture(_ data: ChatChartData, theme: DesktopTheme, dark: Bool,
                                    narrow: Bool, to file: URL) async throws {
        let context = ChatChartContext(chart: data.chart, visibleIndices: data.indices(hiding: []),
                                       selection: .constant(nil), zoom: .constant(1), resetID: 0,
                                       isExpanded: false, language: !narrow ? .simplifiedChinese : .english)
        let palette = theme.palette(dark: dark)
        let view = ChatChartGraphic(data: data, context: context, hidden: []) { _ in }
            .frame(width: narrow ? 320 : 704)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(palette.text.color)
            .background(palette.surface.color)
            .environment(\.desktopAccent, DesktopAccent(theme: theme))
            .environment(\.desktopTypography, narrow ? DesktopTypography(ui: 17, content: 22) : DesktopTypography())
            .environment(\.colorScheme, dark ? .dark : .light)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        #expect(host.bounds.width == (narrow ? 320 : 704))
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
        try bytes.write(to: file, options: .withoutOverwriting)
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
                                               resetID: 0, isExpanded: false, language: .english)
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
        #expect(ChatChartGraphic.png(data: data, hidden: hidden, language: .simplifiedChinese,
                                    typography: .init(), scheme: .dark, accent: .init(.purple)) == nil)
        let emptySeries = try await data.projectedRows(indices, language: .simplifiedChinese)
        #expect(emptySeries.rows.map { $0.last } == [.null, .null])
        #expect(ChatChartGraphic.canDraw(data.chart, indices: Array(chart.points.indices)))
    }
}
