import AidesCore
import AppKit
import SwiftUI

enum ChatChartInk {
    static func color(_ index: Int, palette: DesktopPalette) -> Color {
        let colors = [palette.link, palette.text.color, palette.addition, palette.warning, palette.deletion]
        return colors[index % colors.count]
    }

    static func dash(_ index: Int) -> [CGFloat] {
        let dashes: [[CGFloat]] = [[], [8, 3], [2, 4], [10, 4, 2, 4], [5, 4], [12, 5], [3, 3], [8, 3, 2, 3]]
        return dashes[index % dashes.count]
    }
}

/// The same native marks back the live chart and a local PNG. Export creates
/// a fresh viewport so selected points, hover and pan cannot crop the result.
struct ChatChartGraphic: View {
    let data: ChatChartData
    let context: ChatChartContext
    let hidden: Set<Int>
    var toggle: ((Int) -> Void)?
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography

    private var chart: ChatChart { context.chart }
    private var chinese: Bool { context.chinese }

    private var summary: String {
        let count = context.visibleIndices.count
        let total = chart.points.count
        var parts: [String] = []
        if chart.sample { parts.append(chinese ? "示例数据" : "Example data") }
        if count != total {
            parts.append(chinese ? "显示 \(count) / \(total) 行" : "\(count) of \(total) rows")
        } else {
            parts.append(chinese ? "共 \(total) 行" : "\(total) " + (total == 1 ? "row" : "rows"))
        }
        if let unit = chart.unit { parts.append(unit) }
        if [.timeline, .gantt, .calendarHeatmap].contains(chart.kind) || chart.timeZone != nil {
            parts.append(chart.timeZone ?? "UTC")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: chart.title)
                .desktopContentFont().fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: summary)
                .desktopUIFont(.callout, monospacedDigit: true)
                .foregroundStyle(chart.sample ? palette.link : palette.text.color)
                .fixedSize(horizontal: false, vertical: true)
            if data.names.count > 1 || data.names.first.flatMap({ $0 }) != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { legend }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 5) { legend }
                }
            }
            // The reading frame embeds marks in a scroll view. Accept the
            // initial click only for local point selection, never for export.
            marks.allowsWindowActivationEvents()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var legend: some View {
        ForEach(data.names.indices, id: \.self) { index in
            let shown = !hidden.contains(index)
            let name = data.names[index] ?? (chinese ? "系列 \(index + 1)" : "Series \(index + 1)")
            if let toggle, data.names.count > 1 {
                let last = shown && hidden.count + 1 == data.names.count
                Button {
                    if last { hidden.sorted().forEach(toggle) } else { toggle(index) }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: shown ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(shown ? palette.link : palette.text.color)
                        key(index, name: name, shown: shown)
                    }
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(last ? (chinese ? "显示全部系列" : "Show all series") :
                        (shown ? (chinese ? "隐藏系列" : "Hide series") : (chinese ? "显示系列" : "Show series")))
                .accessibilityLabel(Text(verbatim: name))
                .accessibilityValue(shown ? (chinese ? "可见" : "Visible") : (chinese ? "已隐藏" : "Hidden"))
                .accessibilityHint(last ? (chinese ? "显示全部系列" : "Show all series") : "")
                .accessibilityIdentifier("chat-chart-series-\(index)")
            } else if shown {
                key(index, name: name, shown: true)
            }
        }
    }

    private func key(_ index: Int, name: String, shown: Bool) -> some View {
        HStack(spacing: 5) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 2))
                path.addLine(to: CGPoint(x: 30, y: 2))
            }
            .stroke(ChatChartInk.color(index, palette: palette),
                    style: StrokeStyle(lineWidth: palette.increased ? 3 : 2, dash: ChatChartInk.dash(index)))
            .frame(width: 30, height: 4)
            .accessibilityHidden(true)
            Text(verbatim: name).strikethrough(!shown)
                .desktopUIFont(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // All recognized kinds use native marks. Invalid trends have only a
    // textual fallback. Keep their source rows available but skip image export.
    static func canDraw(_ chart: ChatChart, indices: [Int]) -> Bool {
        guard !indices.isEmpty else { return false }
        switch chart.kind {
        case .line, .area:
            return (try? ChatTrendPlot(chart: chart, visibleIndices: indices)) != nil
        default:
            return true
        }
    }

    @ViewBuilder private var marks: some View {
        switch chart.kind {
        case .line, .area: ChatTrendChart(context: context)
        case .bar, .horizontalBar, .stackedBar: ChatBarChart(context: context)
        case .pie, .donut: ChatShareChart(context: context)
        case .histogram, .boxPlot, .scatter: ChatDistributionChart(context: context)
        case .timeline, .gantt, .calendarHeatmap: ChatTimeChart(context: context)
        case .map, .route: ChatMapChart(context: context)
        case .function, .parametric: ChatFunctionChart(context: context)
        }
    }

    static func png(data: ChatChartData, hidden: Set<Int>, chinese: Bool, typography: DesktopTypography,
                    scheme: ColorScheme, accent: DesktopAccent) -> Data? {
        let indices = data.indices(hiding: hidden)
        guard canDraw(data.chart, indices: indices) else { return nil }
        let context = ChatChartContext(chart: data.chart, visibleIndices: indices,
                                       selection: .constant(nil), zoom: .constant(1),
                                       resetID: 0, isExpanded: true, chinese: chinese)
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        environment.desktopAccent = accent
        let palette = environment.desktopPalette
        let graphic = ChatChartGraphic(data: data, context: context, hidden: hidden)
            .padding(32).frame(width: 960).background(palette.surface.color)
            .foregroundStyle(palette.text.color)
            .environment(\.colorScheme, scheme)
            .environment(\.desktopTypography, typography)
            .environment(\.desktopAccent, accent)
        let renderer = ImageRenderer(content: graphic)
        renderer.scale = 2
        guard let image = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}
