import AidesCore
import AppKit
import SwiftUI

struct ChatBarChart: View {
    private typealias Viewport = ChatBarPlot.Viewport
    let context: ChatChartContext
    private let plot: ChatBarPlot?
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @ViewState private var offset: CGFloat = 0
    @ViewState private var hover: Int?
    @GestureState private var drag = CGSize.zero
    @GestureState private var magnification = 1.0
    @FocusState private var focused: Bool

    init(context: ChatChartContext) {
        self.context = context
        plot = ChatBarPlot(chart: context.chart, visibleIndices: context.visibleIndices)
    }

    private var language: AppLanguage { context.language }
    private var selected: Int? { hover ?? context.selection.wrappedValue }
    private var labelSize: CGFloat { max(typography.pointSize(for: .callout), typography.contentSize * 0.75) }
    private var hint: String {
        L10n.text("Click or use arrow keys to inspect bars. Drag to pan after zooming.", language: language)
    }

    private func number(_ value: Double) -> String {
        if abs(value) >= 1e9 || (value != 0 && abs(value) < 0.0001) { return context.number(value) }
        return value.formatted(.number.locale(language.locale).precision(.significantDigits(1...15)))
    }

    private func readout(_ plot: ChatBarPlot) -> String {
        let chart = context.chart
        let unit = chart.unit.map { " " + $0 } ?? ""
        if let selected, let group = plot.category[selected], let value = chart.points[selected].y {
            let point = chart.points[selected]
            let net = plot.stacked ? L10n.text("Net \(number(plot.groups[group].total))\(unit)", id: "plot.bar.netTotal", language: language) : nil
            return [number(value) + unit, context.pointName(point.label, series: point.series), net]
                .compactMap { $0 }.joined(separator: "\n")
        }
        if plot.stacked, let top = plot.groups.max(by: { $0.total < $1.total }) {
            return L10n.text("Highest net total \(number(top.total))\(unit)\n\(top.label)", id: "plot.bar.highest", language: language)
        }
        let low = plot.observations.lowerBound, high = plot.observations.upperBound
        let range = L10n.text("Range \(number(low)) – \(number(high))\(unit)", id: "plot.bar.range", language: language)
        return [range, context.axes].compactMap { $0 }.joined(separator: "\n")
    }

    var body: some View {
        if let plot {
            let caption = readout(plot)
            VStack(alignment: .leading, spacing: 5) {
                GeometryReader { proxy in
                    interactivePlot(plot, size: proxy.size, caption: caption)
                }
                .frame(height: height(plot))
                // Merely passing over a compact chart must not shift the
                // rest of the reply. Hover still outlines the bar and gives
                // its complete readout as help; click or keys pin the text.
                if context.selection.wrappedValue != nil || !plot.simpleColumns || context.axes != nil || context.isExpanded {
                    Text(verbatim: caption)
                        .desktopUIFont(.callout, monospacedDigit: true)
                        .lineLimit((plot.stacked ? 3 : 2)...)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(caption)
                        .accessibilityHidden(true)
                }
            }
            .environment(\.layoutDirection, .leftToRight)
        } else {
            Text(L10n.text("No bars to display. View the data below.", language: language))
                .desktopUIFont(.callout)
        }
    }

    private func height(_ plot: ChatBarPlot) -> CGFloat {
        if !context.isExpanded && plot.simpleColumns {
            return labelSize * (plot.observations.lowerBound < 0 ? 13.5 : 11.5)
        }
        return max(195, typography.uiSize * (context.isExpanded ? 26 : 16))
    }

    /// Hide the numeric axis only when every visible value gets a direct
    /// label. The width check uses the same tabular font as the Canvas.
    private func directLabels(_ plot: ChatBarPlot, width: CGFloat) -> Bool {
        guard plot.simpleColumns else { return false }
        let budget = width / CGFloat(plot.groups.count) - 6
        guard budget >= labelSize else { return false }
        let font = NSFont.monospacedDigitSystemFont(ofSize: labelSize, weight: .semibold)
        return plot.groups.allSatisfy { group in
            let value = number(group.bars[0].value) as NSString
            return value.size(withAttributes: [.font: font]).width <= budget
        }
    }

    private func interactivePlot(_ plot: ChatBarPlot, size: CGSize, caption: String) -> some View {
        let font = labelSize
        let direct = directLabels(plot, width: size.width)
        let left = direct ? 0 : min(size.width * (plot.horizontal ? 0.4 : 0.3), font * (plot.horizontal ? 12 : 5))
        let top = font * (plot.horizontal ? 1 : 1.85)
        let bottom = font * (!plot.horizontal && !plot.stacked && plot.observations.lowerBound < 0 ? 3.85 : 2)
        let right = direct ? 0 : plot.horizontal ? min(size.width * 0.15, font * 4) : 5
        let box = CGRect(x: left, y: top, width: max(1, size.width - left - right),
                         height: max(1, size.height - top - bottom))
        let scale = context.zoom.wrappedValue * magnification
        let base = Viewport(plot: plot, box: box, zoom: scale, offset: offset)
        let viewport = Viewport(plot: plot, box: box, zoom: scale, offset: base.dragged(by: drag))
        return Canvas { graphics, _ in
            axes(&graphics, viewport, direct: direct)
            marks(&graphics, viewport, size: size)
        }
        .contentShape(Rectangle())
        .focusable()
        .focused($focused)
        .onContinuousHover { phase in
            if case .active(let point) = phase, drag == .zero { hover = viewport.hit(point) }
            else { hover = nil }
        }
        .onTapGesture { point in
            focused = true
            hover = nil
            context.selection.wrappedValue = viewport.hit(point)
        }
        .gesture(DragGesture(minimumDistance: 3)
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { offset = base.dragged(by: $0.translation); hover = nil })
        .simultaneousGesture(MagnifyGesture()
            .updating($magnification) { value, state, _ in state = value.magnification }
            .onEnded { value in
                context.zoom.wrappedValue = min(8, max(1, context.zoom.wrappedValue * value.magnification))
            })
        .onChartFocus(context, box: box, scale: scale) { _, reset in
            revealSelection(in: reset ? Viewport(plot: plot, box: box, zoom: scale, offset: 0) : base)
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
            guard key.modifiers.isEmpty else { return .ignored }
            advance(key.key == .rightArrow || key.key == .downArrow, plot: plot)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: context.chart.title))
        .accessibilityValue(Text(verbatim: caption))
        .accessibilityHint(Text(verbatim: hint))
        .accessibilityAdjustableAction { direction in advance(direction == .increment, plot: plot) }
        .accessibilityIdentifier("chat-bar-chart")
        .help(hover == nil ? hint : caption)
    }

    private func revealSelection(in viewport: Viewport) {
        hover = nil
        if let index = context.selection.wrappedValue, let group = viewport.plot.category[index] {
            offset = viewport.revealing(group)
        } else { offset = viewport.offset }
    }

    private func advance(_ forward: Bool, plot: ChatBarPlot) {
        hover = nil
        context.selection.wrappedValue = plot.next(after: context.selection.wrappedValue, forward: forward)
    }

    private func text(_ string: String) -> Text {
        Text(verbatim: string).font(.system(size: labelSize).monospacedDigit()).foregroundColor(palette.secondary.color)
    }

    private func axes(_ graphics: inout GraphicsContext, _ view: Viewport, direct: Bool) {
        let box = view.box
        let horizontal = view.plot.horizontal
        let ticks = PlotViewport.ticks(view.plot.range)
        let zero = view.coordinate(0)
        var last: CGFloat = -.infinity
        for index in 0...4 where !direct {
            let fraction = CGFloat(index) / 4
            let axis = horizontal ? box.minX + fraction * box.width : box.maxY - fraction * box.height
            if abs(axis - zero) < 1 { continue }
            var grid = Path()
            grid.move(to: horizontal ? CGPoint(x: axis, y: box.minY) : CGPoint(x: box.minX, y: axis))
            grid.addLine(to: horizontal ? CGPoint(x: axis, y: box.maxY) : CGPoint(x: box.maxX, y: axis))
            graphics.stroke(grid, with: .color(palette.text.color.opacity(palette.increased ? 0.35 : 0.15)))
            let label = graphics.resolve(text(ticks[index]))
            let width = label.measure(in: CGSize(width: 8192, height: 100)).width
            if horizontal {
                let center = index == 0 ? box.minX : (index == 4 ? box.maxX - width / 2 : axis)
                let rightTick = graphics.resolve(text(ticks[4])).measure(in: CGSize(width: 8192, height: 100)).width
                if index != 4, center + width / 2 + 6 > box.maxX - rightTick { continue }
                guard width < box.width, center - width / 2 > last + 6,
                      abs(center - zero) > width / 2 + typography.uiSize else { continue }
                graphics.draw(label, at: CGPoint(x: center, y: box.maxY + 5), anchor: .top)
                last = center + width / 2
            } else if width + 5 <= box.minX, abs(axis - zero) > typography.uiSize * 1.3 {
                graphics.draw(label, at: CGPoint(x: box.minX - 5, y: axis), anchor: .trailing)
            }
        }
        var line = Path()
        line.move(to: horizontal ? CGPoint(x: zero, y: box.minY) : CGPoint(x: box.minX, y: zero))
        line.addLine(to: horizontal ? CGPoint(x: zero, y: box.maxY) : CGPoint(x: box.maxX, y: zero))
        graphics.stroke(line, with: .color(direct ? palette.edge.color : palette.text.color.opacity(0.75)))
        if direct { return }
        if horizontal {
            graphics.draw(text("0"), at: CGPoint(x: min(zero, box.maxX - typography.uiSize / 2), y: box.maxY + 5), anchor: .top)
        } else {
            graphics.draw(text("0"), at: CGPoint(x: box.minX - 5, y: zero), anchor: .trailing)
        }
    }

    private func marks(_ graphics: inout GraphicsContext, _ view: Viewport, size: CGSize) {
        var layer = graphics
        let box = view.box
        layer.clip(to: Path(box.insetBy(dx: -1, dy: -1)))
        let selected = self.selected
        var outline: Path?
        let font = labelSize
        let interval = max(1, Int(ceil((font * 1.55 + 4) / view.step)))
        let single = view.plot.singleSeries && !view.plot.stacked
        let regular = palette.shade.mix(palette.accent, palette.increased ? 0.78 : 0.52).color
        for group in view.visible {
            let bucket = view.plot.groups[group]
            let center = view.center(group)
            for (slot, bar) in bucket.bars.enumerated() {
                let rect = view.rect(group: group, slot: slot)
                let peak = view.plot.isPeak(bar)
                let color = single ? (peak ? palette.accent.color : regular) : ChatChartInk.color(bar.series, palette: palette)
                if bar.value == 0 {
                    let dot = Path(ellipseIn: CGRect(x: rect.midX - 2, y: rect.midY - 2, width: 4, height: 4))
                    layer.fill(dot, with: .color(color))
                } else if single {
                    let radius = min(4, rect.width / 2, rect.height / 2)
                    let radii = RectangleCornerRadii(
                        topLeading: (bar.value < 0) == view.plot.horizontal ? radius : 0,
                        bottomLeading: bar.value < 0 ? radius : 0,
                        bottomTrailing: (bar.value < 0) != view.plot.horizontal ? radius : 0,
                        topTrailing: bar.value > 0 ? radius : 0
                    )
                    let path = UnevenRoundedRectangle(cornerRadii: radii).path(in: rect)
                    layer.fill(path, with: .color(color))
                    if palette.increased {
                        layer.stroke(path, with: .color(palette.text.color), lineWidth: 1)
                    }
                } else {
                    let path = Path(rect)
                    layer.fill(path, with: .color(color.opacity(palette.increased ? 1 : 0.82)))
                    if min(rect.width, rect.height) > 5 {
                        layer.stroke(path, with: .color(palette.surface.color), lineWidth: 1.5)
                        let inset = Path(rect.insetBy(dx: 1.5, dy: 1.5))
                        layer.stroke(inset, with: .color(palette.surface.color.opacity(0.85)),
                                     style: StrokeStyle(lineWidth: 1, dash: ChatChartInk.dash(bar.series)))
                    }
                }
                if bar.index == selected { outline = Path(rect.insetBy(dx: -1.5, dy: -1.5)) }
                if !view.plot.stacked {
                    let available = view.labelSpace(group: group, slot: slot)
                    valueLabel(&graphics, bar: bar, peak: peak, rect: rect, space: available,
                               horizontal: view.plot.horizontal, width: size.width)
                }
            }
            guard group.isMultiple(of: interval) else { continue }
            let horizontal = view.plot.horizontal
            let width = horizontal ? box.minX - 8 : min(view.step * CGFloat(interval) - 3, 2 * min(center - box.minX, box.maxX - center))
            guard width >= font, !horizontal || (box.minY...box.maxY).contains(center) else { continue }
            let label = fitted(bucket.label, width: width, graphics: graphics)
            if horizontal {
                graphics.draw(label, at: CGPoint(x: box.minX - 6, y: center), anchor: .trailing)
            } else {
                graphics.draw(label, at: CGPoint(x: center, y: size.height - font * 2 + 5), anchor: .top)
                if view.plot.stacked {
                    let total = graphics.resolve(text(L10n.text("Net \(number(bucket.total))", id: "plot.bar.netLabel", language: language)))
                    if total.measure(in: CGSize(width: 8192, height: 100)).width <= width {
                        graphics.draw(total, at: CGPoint(x: center, y: view.coordinate(bucket.positive) - 4), anchor: .bottom)
                    }
                }
            }
        }
        if let outline {
            layer.stroke(outline, with: .color(palette.surface.color), lineWidth: 4)
            layer.stroke(outline, with: .color(palette.text.color), lineWidth: 2)
        }
    }

    private func valueLabel(_ graphics: inout GraphicsContext, bar: ChatBarPlot.Bar, peak: Bool,
                            rect: CGRect, space: CGFloat, horizontal: Bool, width: CGFloat) {
        guard space >= labelSize / 2 else { return }
        let value = Text(verbatim: number(bar.value))
            .font(.system(size: labelSize, weight: peak ? .semibold : .medium).monospacedDigit())
            .foregroundColor(peak ? palette.link : palette.secondary.color)
        let label = graphics.resolve(value)
        let size = label.measure(in: CGSize(width: 8192, height: 100))
        if horizontal {
            guard size.height <= space else { return }
            let x = rect.maxX + 4
            guard x + size.width <= width else { return }
            graphics.draw(label, at: CGPoint(x: x, y: rect.midY), anchor: .leading)
        } else if size.width <= space {
            let negative = bar.value < 0
            graphics.draw(label, at: CGPoint(x: rect.midX, y: negative ? rect.maxY + 3 : rect.minY - 3),
                          anchor: negative ? .top : .bottom)
        }
    }

    private func fitted(_ label: String, width: CGFloat, graphics: GraphicsContext) -> Text {
        func fits(_ string: String) -> Bool {
            graphics.resolve(text(string)).measure(in: CGSize(width: 8192, height: 100)).width <= width
        }
        guard !fits(label) else { return text(label) }
        var lo = 0, hi = label.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if fits(String(label.prefix(mid)) + "…") { lo = mid } else { hi = mid - 1 }
        }
        return text(String(label.prefix(lo)) + "…")
    }
}
