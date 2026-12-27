import AidesCore
import SwiftUI

/// Desktop and paired clients receive only samples. A line segment always
/// connects two consecutive samples of one series and never spans a move.
struct ChatFunctionChart: View {
    fileprivate typealias Viewport = ChatFunctionPlot.Viewport
    let context: ChatChartContext
    private let plot: ChatFunctionPlot?
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @ViewState private var pan = CGSize.zero
    @ViewState private var hover: Int?
    @GestureState private var drag = CGSize.zero
    @GestureState private var magnification = 1.0
    @FocusState private var focused: Bool

    init(context: ChatChartContext) {
        self.context = context
        plot = ChatFunctionPlot(chart: context.chart, visibleIndices: context.visibleIndices)
    }

    private var hint: String {
        context.chinese
            ? "拖动平移，单击选点。左右键查看样本，按住 Shift 和方向键平移。"
            : "Drag to pan or click a sample. Use ← and → to inspect samples, Shift and arrows to pan."
    }

    private var summary: String {
        let count = context.visibleIndices.count
        let breaks = plot?.breakCount ?? 0
        let samples = context.chinese ? "\(count) 个样本" : "\(count) sample" + (count == 1 ? "" : "s")
        let gaps = context.chinese ? "\(breaks) 处断点" : "\(breaks) break" + (breaks == 1 ? "" : "s")
        let statistics = breaks == 0 ? samples : samples + (context.chinese ? "，" : ", ") + gaps
        return [context.axes, statistics].compactMap { $0 }.joined(separator: "\n")
    }

    private func samplingRange(_ plot: ChatFunctionPlot) -> String {
        func bounds(_ range: ClosedRange<CGFloat>) -> String {
            let labels = PlotViewport.labels([Double(range.lowerBound), Double(range.upperBound)], minimum: 8)
            return "[\(labels[0]), \(labels[1])]"
        }
        let x = (context.chinese ? "样本范围 " : "Sample range ") + "x " + bounds(plot.sampledX)
        return plot.equalScale ? x + (context.chinese ? "，" : ", ") + "y " + bounds(plot.sampledY) : x
    }

    private var readout: String {
        guard let index = hover ?? context.selection.wrappedValue, context.visibleIndices.contains(index),
              context.chart.points.indices.contains(index) else { return summary }
        let point = context.chart.points[index]
        guard let x = point.x, let y = point.y else { return summary }
        let prefix = context.pointName(point.label, series: point.series)
        let coordinates = (context.chart.xLabel ?? "x") + " = " + String(x)
            + "   " + (context.chart.yLabel ?? "y") + " = " + String(y)
        return [coordinates, prefix].compactMap { $0 }.joined(separator: "\n")
    }

    var body: some View {
        if let plot {
            VStack(alignment: .leading, spacing: 6) {
                GeometryReader { proxy in
                    interactivePlot(plot, size: proxy.size)
                }
                .frame(height: max(190, typography.uiSize * (context.isExpanded ? 28 : 16)))
                Text(verbatim: samplingRange(plot))
                    .desktopUIFont(.callout, monospacedDigit: true)
                    .foregroundStyle(palette.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: readout)
                    .desktopUIFont(.callout, monospacedDigit: true)
                    .lineLimit(2...)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(readout)
                    .accessibilityHidden(true)
            }
            .environment(\.layoutDirection, .leftToRight)
        } else {
            Text(verbatim: context.chinese ? "没有可显示的样本。" : "No samples to display.")
                .desktopUIFont(.callout)
        }
    }

    private func interactivePlot(_ plot: ChatFunctionPlot, size: CGSize) -> some View {
        let font = typography.uiSize
        let margin = min(font * 5.5, size.width * 0.3)
        let box = CGRect(x: margin, y: font, width: max(1, size.width - margin - 10),
                         height: max(1, size.height - 3 * font))
        let scale = context.zoom.wrappedValue * magnification
        let base = Viewport(plot: plot, box: box, zoom: scale, pan: pan)
        let view = Viewport(plot: plot, box: box, zoom: scale, pan: base.dragged(by: drag))
        let selected = hover ?? context.selection.wrappedValue
        return Canvas { graphics, _ in
            axes(&graphics, view: view)
            for (index, samples) in plot.series.enumerated() where !samples.isEmpty {
                curve(&graphics, view: view, samples: samples, series: index, selected: selected)
            }
        }
        .contentShape(Rectangle())
        .focusable()
        .focused($focused)
        .onContinuousHover { phase in
            if case .active(let location) = phase, drag == .zero {
                hover = view.nearest(in: plot, to: location)
            } else { hover = nil }
        }
        .onTapGesture { location in
            focused = true
            context.selection.wrappedValue = view.nearest(in: plot, to: location)
            hover = nil
        }
        .gesture(DragGesture(minimumDistance: 3)
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { value in pan = base.dragged(by: value.translation); hover = nil })
        .simultaneousGesture(MagnifyGesture()
            .updating($magnification) { value, state, _ in state = value.magnification }
            .onEnded { value in
                context.zoom.wrappedValue = min(8, max(1, context.zoom.wrappedValue * value.magnification))
                hover = nil
            })
        .onChartFocus(context, box: box, scale: scale) { row, reset in
            hover = nil
            let viewport = reset ? Viewport(plot: plot, box: box, zoom: scale, pan: .zero) : base
            pan = viewport.revealing(row, in: plot)
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
            if key.modifiers == .shift {
                let dx: CGFloat = key.key == .leftArrow ? -1 : key.key == .rightArrow ? 1 : 0
                let dy: CGFloat = key.key == .upArrow ? -1 : key.key == .downArrow ? 1 : 0
                pan = base.dragged(by: CGSize(width: dx * box.width / 8, height: dy * box.height / 8))
                hover = nil
            } else if key.modifiers.isEmpty, key.key == .leftArrow || key.key == .rightArrow {
                advance(key.key == .rightArrow)
            } else { return .ignored }
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: context.chart.title))
        .accessibilityValue(Text(verbatim: readout))
        .accessibilityHint(Text(verbatim: hint))
        .accessibilityAdjustableAction { direction in advance(direction == .increment) }
        .help(hint)
    }

    private func advance(_ forward: Bool) {
        let indices = context.visibleIndices
        guard !indices.isEmpty else { return }
        let old = context.selection.wrappedValue.flatMap { indices.firstIndex(of: $0) }
        let next = old.map { min(indices.count - 1, max(0, $0 + (forward ? 1 : -1))) }
            ?? (forward ? 0 : indices.count - 1)
        hover = nil
        context.selection.wrappedValue = indices[next]
    }
}

extension ChatFunctionPlot.Viewport {
    func revealing(_ row: Int?, in plot: ChatFunctionPlot) -> CGSize {
        guard let row else { return pan }
        for series in plot.series {
            if let sample = series.first(where: { $0.index == row }) {
                let point = screen(project(sample.coordinate))
                guard !box.insetBy(dx: 7, dy: 7).contains(point) else { return pan }
                return dragged(by: CGSize(width: box.midX - point.x, height: box.midY - point.y))
            }
        }
        return pan
    }
}

private extension ChatFunctionChart {
    func axes(_ graphics: inout GraphicsContext, view: Viewport) {
        let box = view.box
        func ticks(_ axis: ClosedRange<CGFloat>) -> [GraphicsContext.ResolvedText] {
            PlotViewport.ticks(Double(axis.lowerBound)...Double(axis.upperBound)).map {
                graphics.resolve(Text(verbatim: $0).font(typography.uiFont(.caption).monospacedDigit())
                    .foregroundColor(palette.text.color))
            }
        }
        let xTicks = ticks(view.x)
        let yTicks = ticks(view.y)
        let widest = xTicks.map { $0.measure(in: box.size).width }.max() ?? 0
        let step = box.width > widest * 8 ? 1 : (box.width > widest * 4 ? 2 : 4)
        var grid = Path()
        for i in 0...4 {
            let x = box.minX + CGFloat(i) * box.width / 4
            let y = box.maxY - CGFloat(i) * box.height / 4
            grid.move(to: CGPoint(x: x, y: box.minY))
            grid.addLine(to: CGPoint(x: x, y: box.maxY))
            grid.move(to: CGPoint(x: box.minX, y: y))
            grid.addLine(to: CGPoint(x: box.maxX, y: y))
            if yTicks[i].measure(in: box.size).width <= box.minX - 4 {
                graphics.draw(yTicks[i], at: CGPoint(x: box.minX - 4, y: y), anchor: .trailing)
            }
            if i.isMultiple(of: step), box.width > widest * 2 || i == 0 {
                graphics.draw(xTicks[i], at: CGPoint(x: x, y: box.maxY + 5),
                              anchor: i == 0 ? .topLeading : i == 4 ? .topTrailing : .top)
            }
        }
        graphics.stroke(grid, with: .color(palette.text.color.opacity(palette.increased ? 0.38 : 0.15)))
        var axes = Path()
        if view.x.contains(0) {
            let x = view.screen(view.project(CGPoint(x: 0, y: view.y.lowerBound))).x
            axes.move(to: CGPoint(x: x, y: box.minY))
            axes.addLine(to: CGPoint(x: x, y: box.maxY))
        }
        if view.y.contains(0) {
            let y = view.screen(view.project(CGPoint(x: view.x.lowerBound, y: 0))).y
            axes.move(to: CGPoint(x: box.minX, y: y))
            axes.addLine(to: CGPoint(x: box.maxX, y: y))
        }
        graphics.stroke(axes, with: .color(palette.text.color.opacity(0.75)))
    }

    func curve(_ graphics: inout GraphicsContext, view: Viewport, samples: [ChatFunctionPlot.Sample],
               series: Int, selected: Int?) {
        let colors = [palette.link, palette.text.color, palette.addition, palette.warning, palette.deletion]
        let ink = colors[series % colors.count]
        let dashes: [[CGFloat]] = [[], [8, 3], [2, 4], [10, 4, 2, 4], [5, 4], [12, 5], [3, 3], [8, 3, 2, 3]]
        var path = Path(), dots = Path()
        var marker: Path?
        var previous = CGPoint.zero
        for (i, sample) in samples.enumerated() {
            let point = view.project(sample.coordinate)
            defer { previous = point }
            let screen = view.screen(point)
            if view.box.contains(screen) {
                if sample.index == selected {
                    marker = Path(ellipseIn: CGRect(x: screen.x - 5, y: screen.y - 5, width: 10, height: 10))
                }
                if sample.startsRun && (i + 1 == samples.count || samples[i + 1].startsRun) {
                    dots.addEllipse(in: CGRect(x: screen.x - 3, y: screen.y - 3, width: 6, height: 6))
                }
            }
            guard !sample.startsRun else { continue }
            let inside = view.box.contains(screen) && view.box.contains(view.screen(previous))
            guard let (a, b) = inside ? (previous, point) : PlotViewport.clipped(previous, point) else { continue }
            let start = view.screen(a)
            if samples[i - 1].startsRun || path.currentPoint != start { path.move(to: start) }
            path.addLine(to: view.screen(b))
        }
        let style = StrokeStyle(lineWidth: palette.increased ? 3 : 2, lineCap: .round,
                                lineJoin: .round, dash: dashes[series % dashes.count])
        graphics.stroke(path, with: .color(ink), style: style)
        graphics.fill(dots, with: .color(ink))
        if let marker {
            graphics.fill(marker, with: .color(palette.surface.color))
            graphics.stroke(marker, with: .color(ink), lineWidth: 2.5)
        }
    }
}
