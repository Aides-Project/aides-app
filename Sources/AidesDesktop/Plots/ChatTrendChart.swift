import AidesCore
import SwiftUI

struct ChatTrendChart: View {
    fileprivate typealias Viewport = ChatTrendPlot.Viewport
    let context: ChatChartContext
    private let result: Result<ChatTrendPlot, Error>
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @ViewState private var hover: Int?
    @ViewState private var offset = 0.0
    @GestureState private var drag: CGFloat = 0
    @GestureState private var magnification = 1.0
    @FocusState private var focused: Bool

    init(context: ChatChartContext) {
        self.context = context
        result = Result { try ChatTrendPlot(chart: context.chart, visibleIndices: context.visibleIndices) }
    }

    private var language: AppLanguage { context.language }
    private var chart: ChatChart { context.chart }
    private var selection: Int? { hover ?? context.selection.wrappedValue }

    private var hint: String {
        L10n.text("Click or use the arrow keys to inspect values. When zoomed, drag or use Shift and arrows to pan.", language: language)
    }

    private func readout(_ plot: ChatTrendPlot) -> String {
        let unit = chart.unit.map { " " + $0 } ?? ""
        if let index = selection, context.visibleIndices.contains(index), chart.points.indices.contains(index) {
            let row = chart.points[index]
            let y = row.y.map { context.number($0) + unit } ?? (L10n.text("Missing", id: "plot.missing", language: language))
            let x = row.x.map { (chart.xLabel ?? "x") + " = " + context.number($0) }
            let value = x.map { $0 + "   " + (chart.yLabel ?? "y") + " = " + y } ?? y
            return [value, context.pointName(row.label, series: row.series)].compactMap { $0 }.joined(separator: "\n")
        }
        let range = context.number(plot.values.lowerBound) + " – " + context.number(plot.values.upperBound) + unit
        let gaps = plot.hasGaps ? (L10n.text("Gaps indicate missing data", language: language)) : nil
        return [range, gaps, context.axes].compactMap { $0 }.joined(separator: "\n")
    }

    var body: some View {
        switch result {
        case .success(let plot):
            VStack(alignment: .leading, spacing: 6) {
                GeometryReader { proxy in
                    interactive(plot, size: proxy.size)
                }
                .frame(height: max(190, typography.uiSize * (context.isExpanded ? 26 : 15)))
                Text(verbatim: readout(plot))
                    .desktopUIFont(.callout, monospacedDigit: true)
                    .lineLimit(2...)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(readout(plot)).accessibilityHidden(true)
            }
            .environment(\.layoutDirection, .leftToRight)
        case .failure(let error):
            if case ChatTrendPlot.Failure.noValues = error {
                Text(L10n.text("No values in the selected series. View the data below.", language: language))
                    .desktopUIFont(.callout)
            } else {
                Text(L10n.text("Duplicate or mixed horizontal coordinates. View the data below.", language: language))
                    .desktopUIFont(.callout)
            }
        }
    }

    private func interactive(_ plot: ChatTrendPlot, size: CGSize) -> some View {
        let font = typography.uiSize
        let margin = min(font * 4, size.width * 0.26)
        let box = CGRect(x: margin, y: font, width: max(1, size.width - margin - 10),
                         height: max(1, size.height - 4 * font))
        let zoom = context.zoom.wrappedValue * magnification
        let base = Viewport(plot: plot, box: box, zoom: zoom, offset: offset)
        let view = Viewport(plot: plot, box: box, zoom: zoom, offset: base.dragged(drag))
        let selected = selection
        return Canvas { graphics, _ in
            axes(&graphics, view: view)
            graphics.clip(to: Path(box.insetBy(dx: -7, dy: -12)))
            for (key, samples) in plot.series.enumerated() where !samples.isEmpty {
                marks(&graphics, view: view, samples: samples, key: key, selected: selected)
            }
        }
        .contentShape(Rectangle())
        .focusable().focused($focused)
        .onContinuousHover { phase in
            if case .active(let location) = phase, drag == 0 { hover = view.nearest(location) }
            else { hover = nil }
        }
        .onTapGesture { location in
            focused = true
            hover = nil
            context.selection.wrappedValue = view.nearest(location)
        }
        .gesture(DragGesture(minimumDistance: 3)
            .updating($drag) { value, state, _ in state = value.translation.width }
            .onEnded { value in offset = base.dragged(value.translation.width); hover = nil })
        .simultaneousGesture(MagnifyGesture()
            .updating($magnification) { value, state, _ in state = value.magnification }
            .onEnded { value in
                context.zoom.wrappedValue = min(8, max(1, context.zoom.wrappedValue * value.magnification))
                hover = nil
            })
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            let forward = press.key == .rightArrow
            if press.modifiers == .shift {
                offset = base.dragged(box.width * (forward ? -0.25 : 0.25))
                hover = nil
            } else if press.modifiers.isEmpty {
                advance(forward, plot: plot)
            } else { return .ignored }
            return .handled
        }
        .onChartFocus(context, box: box, scale: zoom) { row, reset in
            hover = nil
            let viewport = reset ? Viewport(plot: plot, box: box, zoom: zoom, offset: 0) : base
            offset = viewport.revealing(row)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("chat-trend-chart")
        .accessibilityLabel(Text(verbatim: chart.title))
        .accessibilityHint(Text(verbatim: hint))
        .accessibilityValue(Text(verbatim: readout(plot)))
        .accessibilityAdjustableAction { direction in advance(direction == .increment, plot: plot) }
        .help(hint)
    }

    private func advance(_ forward: Bool, plot: ChatTrendPlot) {
        let indices = plot.series.flatMap { $0.map(\.index) }
        guard !indices.isEmpty else { return }
        let current = context.selection.wrappedValue.flatMap { indices.firstIndex(of: $0) }
        let next = current.map { min(indices.count - 1, max(0, $0 + (forward ? 1 : -1))) }
        hover = nil
        context.selection.wrappedValue = indices[next ?? (forward ? 0 : indices.count - 1)]
    }
}

private extension ChatTrendChart {
    func axes(_ graphics: inout GraphicsContext, view: Viewport) {
        let box = view.box
        let text = palette.text.color
        func label(_ string: String) -> GraphicsContext.ResolvedText {
            graphics.resolve(Text(verbatim: string).font(typography.uiFont(.caption).monospacedDigit()).foregroundColor(text))
        }
        var grid = Path()
        for (i, value) in PlotViewport.ticks(view.plot.y).enumerated() {
            let y = box.maxY - CGFloat(i) * box.height / 4
            grid.move(to: CGPoint(x: box.minX, y: y))
            grid.addLine(to: CGPoint(x: box.maxX, y: y))
            let tick = label(value)
            if tick.measure(in: box.size).width <= box.minX - 8 {
                graphics.draw(tick, at: CGPoint(x: box.minX - 8, y: y), anchor: .trailing)
            }
        }
        graphics.stroke(grid, with: .color(text.opacity(palette.increased ? 0.35 : 0.15)))
        if view.plot.y.contains(0) {
            var zero = Path()
            zero.move(to: CGPoint(x: box.minX, y: view.y(0)))
            zero.addLine(to: CGPoint(x: box.maxX, y: view.y(0)))
            graphics.stroke(zero, with: .color(text.opacity(0.55)))
        }
        var ticks = view.plot.ticks
        if ticks.isEmpty {
            let axis = view.plot.x
            let width = axis.upperBound - axis.lowerBound
            let start = axis.lowerBound + width * (0.5 + view.offset - 0.5 / view.zoom)
            let end = axis.lowerBound + width * (0.5 + view.offset + 0.5 / view.zoom)
            ticks = PlotViewport.ticks(start...end).enumerated().map { i, name in
                (start + (end - start) * Double(i) / 4, name)
            }
        }
        let visible = ticks.filter { view.x($0.value) >= box.minX - 0.01 && view.x($0.value) <= box.maxX + 0.01 }
        var left: CGFloat = 0
        var right = box.maxX + 6
        // Reserve the last visible label before fitting interior ones. Bound
        // text measurement even when a chart has thousands of dense samples.
        let step = max(1, visible.count / max(1, Int(box.width / 24)))
        let order = [visible.count - 1] + Array(stride(from: 0, to: visible.count - 1, by: step))
        for i in order where i >= 0 {
            let item = visible[i]
            let tick = label(item.label)
            let width = tick.measure(in: CGSize(width: 10_000, height: 200)).width
            let x = min(box.maxX + 6 - width, max(0, view.x(item.value) - width / 2))
            guard x >= left, x + width <= right + 0.01 else { continue }
            graphics.draw(tick, at: CGPoint(x: x, y: box.maxY + 13), anchor: .topLeading)
            if i == visible.count - 1 { right = x - 8 } else { left = x + width + 8 }
        }
    }

    func marks(_ graphics: inout GraphicsContext, view: Viewport, samples: [ChatTrendPlot.Sample],
               key: Int, selected: Int?) {
        let color = ChatChartInk.color(key, palette: palette)
        var stroke = Path(), fill = Path(), dots = Path(), gaps = Path()
        var marker: Path?
        var previous: CGPoint?
        let dense = CGFloat(samples.count) > view.box.width * view.zoom / 10
        for (i, sample) in samples.enumerated() {
            let p = view.position(sample)
            if sample.index == selected {
                marker = Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10))
            }
            guard sample.y != nil else {
                gaps.move(to: CGPoint(x: p.x - 3, y: p.y))
                gaps.addLine(to: CGPoint(x: p.x + 3, y: p.y))
                previous = nil
                continue
            }
            if !sample.startsRun, let previous {
                stroke.addLine(to: p)
                if chart.kind == .area {
                    fill.move(to: CGPoint(x: previous.x, y: view.y(0)))
                    fill.addLine(to: previous)
                    fill.addLine(to: p)
                    fill.addLine(to: CGPoint(x: p.x, y: view.y(0)))
                    fill.closeSubpath()
                }
            } else { stroke.move(to: p) }
            if !dense || (sample.startsRun && (i + 1 == samples.count || samples[i + 1].startsRun)) {
                dots.addEllipse(in: CGRect(x: p.x - 2.8, y: p.y - 2.8, width: 5.6, height: 5.6))
            }
            previous = p
        }
        graphics.fill(fill, with: .color(color.opacity(palette.increased ? 0.23 : 0.14)))
        graphics.stroke(stroke, with: .color(color), style: StrokeStyle(lineWidth: palette.increased ? 3 : 2,
                        lineCap: .round, lineJoin: .round, dash: ChatChartInk.dash(key)))
        graphics.fill(dots, with: .color(color))
        graphics.stroke(gaps, with: .color(color), lineWidth: 2)
        if let marker {
            graphics.fill(marker, with: .color(palette.surface.color))
            graphics.stroke(marker, with: .color(color), lineWidth: 2.5)
        }
    }
}

extension ChatTrendPlot.Viewport {
    func revealing(_ index: Int?) -> Double {
        guard let index else { return offset }
        for group in plot.series {
            if let sample = group.first(where: { $0.index == index }) {
                let position = x(sample.x)
                return position < box.minX || position > box.maxX ? dragged(box.midX - position) : offset
            }
        }
        return offset
    }
}
