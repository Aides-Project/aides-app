import AidesCore
import SwiftUI

struct ChatDistributionChart: View {
    fileprivate typealias Plot = ChatDistributionPlot
    fileprivate typealias Viewport = Plot.Viewport
    let context: ChatChartContext
    private let plot: Plot?
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @ViewState private var pan = CGSize.zero
    @ViewState private var hover: Int?
    @GestureState private var drag = CGSize.zero
    @FocusState private var focused: Bool

    init(context: ChatChartContext) {
        self.context = context
        plot = Plot(chart: context.chart, visibleIndices: context.visibleIndices)
    }

    private var language: AppLanguage { context.language }
    private var hint: String {
        L10n.text("Click or use ← and → to select a sample. After zooming, drag or use Shift and arrows to pan.", language: language)
    }

    private func number(_ value: Double) -> String {
        context.number(value)
    }

    private func summary(_ plot: Plot) -> String {
        let name = context.chart.yLabel ?? L10n.text("Value", id: "plot.value", language: language)
        if plot.kind == .histogram {
            let peak = plot.bins.map(\.count).max() ?? 0
            if plot.bins.count == 1, let bin = plot.bins.first, bin.lower == bin.upper {
                return L10n.text("\(name) = \(number(bin.lower)) (n = \(peak.formatted(.number.locale(language.locale))))",
                                 language: language)
            }
            return L10n.plural("plot.bins", count: plot.bins.count,
                               values: [name, peak.formatted(.number.locale(language.locale))], language: language)
        }
        if plot.kind == .boxPlot {
            let n = plot.boxes.reduce(0) { $0 + $1.outliers.count }
            return L10n.plural("plot.outliers", count: n, values: [name], language: language)
        }
        return context.axes ?? ""
    }

    private func readout(_ plot: Plot, selected: Int?) -> String {
        guard let row = selected, let sample = plot.samples.first(where: { $0.index == row }) else {
            if let box = plot.boxes.first {
                if plot.boxes.count == 1 { return details(box) }
                let names = plot.boxes.map { stats in
                    let name = plot.samples.first { $0.series == stats.series }.flatMap { context.chart.points[$0.index].series }
                    return (name ?? "#\(stats.series + 1)") + " \(number(stats.median))"
                }
                return L10n.text("Medians\n\(context.joined(names))", id: "plot.medians", language: language)
            }
            let range = "\(number(plot.samples[0].x)) … \(number(plot.samples[plot.samples.count - 1].x))"
            if plot.kind == .histogram {
                return L10n.text("Observed range \(range)", id: "plot.observedRange", language: language)
            }
            let values = plot.samples.map(\.y)
            return "x \(range)\ny \(number(values.min()!)) … \(number(values.max()!))"
        }
        let point = context.chart.points[row]
        let name = context.pointName(point.label, series: point.series)
        let label = name.map { "\($0) (#\(row + 1))" } ?? "#\(row + 1)"
        if let (bin, segment) = plot.bin(for: row) {
            let bounds = "[\(number(bin.lower)), \(number(bin.upper))" + (bin.closed ? "]" : ")")
            let count = bin.count == segment.rows.count ? "\(bin.count)" : "\(segment.rows.count) / \(bin.count)"
            return L10n.text("\(label) = \(number(sample.y))\n\(bounds) Count \(count)", id: "plot.binReadout", language: language)
        }
        if let box = plot.boxes.first(where: { $0.series == sample.series }) {
            let outlier = sample.y < box.lower || sample.y > box.upper
            let value = "\(label) = \(number(sample.y))"
            let reading = outlier ? L10n.text("\(value) (Outlier)", id: "plot.outlier", language: language) : value
            return reading + "\n" + details(box)
        }
        return "x = \(number(sample.x))   y = \(number(sample.y))\n\(label)"
    }

    private func details(_ box: Plot.Box) -> String {
        let median = L10n.text("Median \(number(box.median))", id: "plot.median", language: language)
        let whiskers = L10n.text("Whiskers \(number(box.lower)) … \(number(box.upper))", id: "plot.whiskers", language: language)
        return context.joined(["Q1 \(number(box.q1))", median, "Q3 \(number(box.q3))"]) + "\n" + whiskers
    }

    var body: some View {
        if let plot {
            let value = readout(plot, selected: hover ?? context.selection.wrappedValue)
            let height = max(typography.uiSize * (context.isExpanded ? 24 : 14), 185)
            let boxHeight = max(118, CGFloat(plot.boxes.count) * 3.4 * typography.uiSize + 3 * typography.uiSize)
            VStack(alignment: .leading, spacing: 6) {
                let caption = summary(plot)
                if !caption.isEmpty {
                    Text(verbatim: caption).desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                }
                GeometryReader { proxy in
                    graph(plot, size: proxy.size, value: value)
                }
                .frame(height: plot.kind == .boxPlot ? boxHeight : height)
                Text(verbatim: value)
                    .desktopUIFont(.callout, monospacedDigit: true)
                    .lineLimit(3...)
                    .fixedSize(horizontal: false, vertical: true).help(value)
                    .accessibilityHidden(true)
            }
            .environment(\.layoutDirection, .leftToRight)
        } else {
            Text(verbatim: L10n.text("No observations to plot. View the data below.", language: language))
                .desktopUIFont(.callout)
        }
    }

    private func graph(_ plot: Plot, size: CGSize, value: String) -> some View {
        let font = typography.uiSize
        let margin = min(size.width * 0.3, font * (plot.kind == .histogram ? 3 : 5))
        let box = CGRect(x: margin, y: font * 0.7, width: max(1, size.width - margin - 6),
                         height: max(1, size.height - 2.7 * font))
        let zoom = context.zoom.wrappedValue
        let base = Viewport(plot: plot, box: box, zoom: zoom, pan: pan)
        let view = Viewport(plot: plot, box: box, zoom: zoom, pan: base.dragged(by: drag))
        let active = hover ?? context.selection.wrappedValue
        return Canvas { graphics, _ in
            axes(&graphics, view)
            graphics.clip(to: Path(box))
            for bin in plot.bins {
                for segment in bin.segments {
                    let rect = view.rect(bin, segment)
                    let selected = active.map { segment.rows.contains($0) } ?? false
                    let path = Path(rect.insetBy(dx: min(1, rect.width / 8), dy: 0))
                    fill(&graphics, path, series: segment.series, selected: selected)
                }
            }
            for (slot, stats) in plot.boxes.enumerated() {
                drawBox(&graphics, stats, center: view.midline(slot), view: view)
            }
            if plot.kind == .scatter { scatter(&graphics, view) }
            if plot.kind != .histogram, let sample = plot.samples.first(where: { $0.index == active }) {
                let p = view.location(sample)
                let marker = Path(ellipseIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12))
                graphics.fill(marker, with: .color(palette.surface.color))
                graphics.stroke(marker, with: .color(palette.text.color), lineWidth: 2.5)
            }
        }
        .contentShape(Rectangle()).focusable().focused($focused)
        .onContinuousHover { phase in
            if case .active(let location) = phase, drag == .zero { hover = view.hit(location) }
            else { hover = nil }
        }
        .onTapGesture { location in
            focused = true
            context.selection.wrappedValue = view.hit(location)
            hover = nil
        }
        .gesture(DragGesture(minimumDistance: 4)
            .updating($drag) { event, state, _ in state = event.translation }
            .onEnded { event in pan = base.dragged(by: event.translation); hover = nil })
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
            let modifiers = key.modifiers.intersection([.shift, .option, .command, .control])
            if modifiers == .shift {
                let dx = key.key == .leftArrow ? -1.0 : key.key == .rightArrow ? 1.0 : 0
                let dy = key.key == .upArrow ? -1.0 : key.key == .downArrow ? 1.0 : 0
                pan = base.dragged(by: CGSize(width: box.width * dx / 5, height: box.height * dy / 5))
                hover = nil
            } else if modifiers.isEmpty, key.key == .leftArrow || key.key == .rightArrow {
                advance(key.key == .rightArrow, in: view)
            } else { return .ignored }
            return .handled
        }
        .onChartFocus(context, box: box, scale: zoom) { row, reset in
            hover = nil
            let viewport = reset ? Viewport(plot: plot, box: box, zoom: zoom, pan: .zero) : base
            pan = viewport.revealing(row)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: context.chart.title))
        .accessibilityValue(Text(verbatim: value))
        .accessibilityHint(Text(verbatim: hint))
        .accessibilityAdjustableAction { advance($0 == .increment, in: view) }
        .accessibilityIdentifier("chat-chart-" + plot.kind.rawValue)
        .help(hint)
    }

    private func advance(_ forward: Bool, in view: Viewport) {
        hover = nil
        context.selection.wrappedValue = view.plot.next(after: context.selection.wrappedValue, forward: forward)
    }
}

extension ChatDistributionPlot.Viewport {
    func revealing(_ row: Int?) -> CGSize {
        guard let row, let sample = plot.samples.first(where: { $0.index == row }) else {
            return dragged(by: .zero)
        }
        let mark = location(sample)
        if box.insetBy(dx: 7, dy: 7).contains(mark) { return dragged(by: .zero) }
        return dragged(by: CGSize(width: box.midX - mark.x, height: box.midY - mark.y))
    }
}

private extension ChatDistributionChart {
    func axes(_ graphics: inout GraphicsContext, _ view: Viewport) {
        let box = view.box
        var grid = Path()
        func label(_ value: String) -> GraphicsContext.ResolvedText {
            graphics.resolve(Text(verbatim: value).font(typography.uiFont(.caption).monospacedDigit())
                .foregroundColor(palette.text.color))
        }
        let size = CGSize(width: 4000, height: 100)
        let edges = view.plot.bins.map(\.lower) + [view.plot.bins.last?.upper].compactMap { $0 }
        let visible = edges.filter(view.x.contains)
        let positions: [CGFloat]
        let ticks: [GraphicsContext.ResolvedText]
        if visible.count >= 2 && visible.first != visible.last {
            positions = visible.map(view.px)
            ticks = PlotViewport.labels(visible, minimum: 4).map(label)
        } else {
            positions = (0...4).map { box.minX + CGFloat($0) * box.width / 4 }
            ticks = PlotViewport.ticks(view.x).map(label)
        }
        let width = ticks.map { $0.measure(in: size).width }.max() ?? 0
        var printed = -CGFloat.infinity
        for (i, x) in positions.enumerated() {
            grid.move(to: CGPoint(x: x, y: box.minY))
            grid.addLine(to: CGPoint(x: x, y: box.maxY))
            let center = min(box.maxX - width / 2, max(x, box.minX + width / 2))
            guard center > printed + width + 6, width <= box.width else { continue }
            if i > 0 && i < positions.count - 1 && center + width + 6 > box.maxX - width / 2 { continue }
            graphics.draw(ticks[i], at: CGPoint(x: center, y: box.maxY + 4), anchor: .top)
            printed = center
        }
        if view.plot.kind == .boxPlot {
            for (slot, stats) in view.plot.boxes.enumerated() {
                guard let row = view.plot.samples.first(where: { $0.series == stats.series }) else { continue }
                let name = context.chart.points[row.index].series ?? "#\(stats.series + 1)"
                let short = label(name)
                let value = short.measure(in: size).width < box.minX - 5 ? short : label("#\(stats.series + 1)")
                graphics.draw(value, at: CGPoint(x: box.minX - 5, y: view.midline(slot)), anchor: .trailing)
            }
        } else {
            let ticks = PlotViewport.ticks(view.y)
            for i in 0...4 {
                if view.plot.kind == .histogram && !(Int(view.y.upperBound) * i).isMultiple(of: 4) { continue }
                let y = box.maxY - CGFloat(i) * box.height / 4
                grid.move(to: CGPoint(x: box.minX, y: y))
                grid.addLine(to: CGPoint(x: box.maxX, y: y))
                let value = label(ticks[i])
                if value.measure(in: size).width < box.minX - 4 {
                    graphics.draw(value, at: CGPoint(x: box.minX - 4, y: y), anchor: .trailing)
                }
            }
        }
        graphics.stroke(grid, with: .color(palette.text.color.opacity(palette.increased ? 0.4 : 0.16)))
    }

    func fill(_ graphics: inout GraphicsContext, _ path: Path, series: Int, selected: Bool = false) {
        let color = ChatChartInk.color(series, palette: palette)
        graphics.fill(path, with: .color(color.opacity(selected ? 0.72 : 0.34)))
        let width: CGFloat = selected ? 3 : palette.increased ? 2 : 1.3
        graphics.stroke(path, with: .color(selected ? palette.text.color : color),
                        style: StrokeStyle(lineWidth: width, dash: ChatChartInk.dash(series)))
    }

    func drawBox(_ graphics: inout GraphicsContext, _ stats: Plot.Box, center: CGFloat, view: Viewport) {
        let h = typography.uiSize * 0.95
        let color = ChatChartInk.color(stats.series, palette: palette)
        let left = view.px(stats.q1), right = view.px(stats.q3)
        let lower = view.px(stats.lower), upper = view.px(stats.upper)
        var whiskers = Path()
        for (end, inner) in [(lower, left), (upper, right)] {
            whiskers.move(to: CGPoint(x: end, y: center - h / 2))
            whiskers.addLine(to: CGPoint(x: end, y: center + h / 2))
            whiskers.move(to: CGPoint(x: end, y: center))
            whiskers.addLine(to: CGPoint(x: inner, y: center))
        }
        graphics.stroke(whiskers, with: .color(color), lineWidth: palette.increased ? 2.5 : 1.5)
        let rect = CGRect(x: left, y: center - h, width: max(1, right - left), height: h * 2)
        fill(&graphics, Path(rect), series: stats.series)
        let median = CGRect(x: view.px(stats.median) - 1.25, y: center - h, width: 2.5, height: h * 2)
        graphics.fill(Path(median), with: .color(palette.text.color))
        var dots = Path()
        for point in stats.outliers {
            dots.addEllipse(in: CGRect(x: view.px(point.x) - 3, y: center - 3, width: 6, height: 6))
        }
        graphics.stroke(dots, with: .color(color), lineWidth: 2)
    }

    func scatter(_ graphics: inout GraphicsContext, _ view: Viewport) {
        // Eight distinct combinations of shape and fill survive monochrome output.
        var paths = Array(repeating: Path(), count: ChatChart.maxSeries)
        for sample in view.plot.samples {
            let p = view.location(sample)
            guard view.box.contains(p) else { continue }
            let key = sample.series
            let frame = CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)
            switch key % 4 {
            case 0: paths[key].addEllipse(in: frame)
            case 1: paths[key].addRect(frame)
            default:
                paths[key].move(to: CGPoint(x: p.x, y: p.y - 4.5))
                let y = key % 4 == 2 ? p.y : p.y + 3.5
                paths[key].addLine(to: CGPoint(x: p.x + 4.5, y: y))
                if key % 4 == 2 { paths[key].addLine(to: CGPoint(x: p.x, y: p.y + 4.5)) }
                paths[key].addLine(to: CGPoint(x: p.x - 4.5, y: y))
                paths[key].closeSubpath()
            }
        }
        for (key, path) in paths.enumerated() where !path.isEmpty {
            let color = ChatChartInk.color(key, palette: palette)
            if key < 4 { graphics.fill(path, with: .color(color.opacity(0.8))) }
            graphics.stroke(path, with: .color(color), lineWidth: palette.increased ? 2 : 1.3)
        }
    }
}
