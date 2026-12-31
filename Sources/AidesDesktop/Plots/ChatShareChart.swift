import AidesCore
import SwiftUI

struct ChatShareChart: View {
    let context: ChatChartContext
    private let plot: ChatSharePlot?
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @ViewState private var hover: Int?
    @FocusState private var focused: Bool

    init(context: ChatChartContext) {
        self.context = context
        plot = ChatSharePlot(chart: context.chart, visibleIndices: context.visibleIndices)
    }

    private var language: AppLanguage { context.language }
    private var current: Int? { hover ?? context.selection.wrappedValue }
    private var unit: String { context.chart.unit.map { " " + $0 } ?? "" }

    var body: some View {
        if let plot {
            VStack(alignment: .leading, spacing: 8) {
                if let fallback = plot.fallback {
                    Text(verbatim: explanation(fallback))
                        .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if plot.rows.count > ChatSharePlot.legendLimit {
                    interactive(plot, dense: true)
                        .frame(height: typography.uiSize * 10)
                    Text(verbatim: L10n.text("In row order. Dense columns show positive and negative extremes.", language: language))
                        .desktopUIFont(.caption).fixedSize(horizontal: false, vertical: true)
                } else if plot.fallback == nil {
                    let diameter = typography.uiSize * (context.isExpanded ? 19 : 14)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 18) {
                            interactive(plot, dense: false).frame(width: diameter, height: diameter)
                            legend(plot).frame(minWidth: typography.uiSize * 18)
                        }
                        VStack(spacing: 8) {
                            interactive(plot, dense: false)
                                .aspectRatio(1, contentMode: .fit)
                                .frame(maxWidth: diameter, maxHeight: diameter)
                            legend(plot)
                        }
                    }
                } else {
                    legend(plot)
                }
                Text(verbatim: readout(plot))
                    .desktopUIFont(.callout, weight: .medium, monospacedDigit: true)
                    .lineLimit(2...).fixedSize(horizontal: false, vertical: true)
                    .help(readout(plot))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.layoutDirection, .leftToRight)
            .onChange(of: context.resetID) { hover = nil }
            .onChange(of: context.visibleIndices) { hover = nil }
            .onChange(of: context.selection.wrappedValue) { hover = nil }
        } else {
            Text(L10n.text("No data to display.", language: language)).desktopUIFont(.callout)
        }
    }

    private func explanation(_ fallback: ChatSharePlot.Fallback) -> String {
        switch fallback {
        case .negative: L10n.text("Shares are undefined for negative values. Showing original values.", language: language)
        case .zero: L10n.text("The total is zero. Showing original values instead of percentages.", language: language)
        case .crowded: L10n.text("Too many categories for clear slices. Comparing original values.", language: language)
        }
    }

    private func number(_ value: Double) -> String {
        if abs(value) < 0.0001 { return context.number(value) }
        return value.formatted(.number.locale(language.locale).precision(.significantDigits(1...15)))
    }

    private func share(_ row: ChatSharePlot.Row, in plot: ChatSharePlot) -> String {
        guard plot.fallback == nil else { return "" }
        let fraction = row.value / plot.total
        func percent(_ value: Double) -> String {
            value.formatted(.percent.locale(language.locale).precision(.fractionLength(0...1)))
        }
        if row.value > 0 && fraction < 0.001 { return "<" + percent(0.001) }
        if fraction > 0.999 && plot.rows.contains(where: { $0.id != row.id && $0.value > 0 }) {
            return ">" + percent(0.999)
        }
        return percent(fraction)
    }

    private func description(_ row: ChatSharePlot.Row, in plot: ChatSharePlot) -> String {
        let position = L10n.text("Row \(row.id + 1)", language: language)
        let ratio = share(row, in: plot)
        let amount = number(row.value) + unit + (ratio.isEmpty ? "" : " (\(ratio))")
        return amount + "\n" + row.label + " (\(position))"
    }

    private func readout(_ plot: ChatSharePlot) -> String {
        if let current, let row = plot.rows.first(where: { $0.id == current }) {
            return description(row, in: plot)
        }
        return L10n.text("Total \(number(plot.total))\(unit)", id: "plot.shareTotal", language: language)
    }

    private func legend(_ plot: ChatSharePlot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(plot.rows) { row in
                Button {
                    context.selection.wrappedValue = row.id
                } label: {
                    HStack(spacing: 8) {
                        Text(verbatim: String(row.id + 1))
                            .desktopUIFont(.caption, weight: .semibold, monospacedDigit: true)
                            .frame(minWidth: typography.uiSize * 1.6, minHeight: typography.uiSize * 1.6)
                            .overlay {
                                RoundedRectangle(cornerRadius: typography.uiSize * 0.8, style: .circular)
                                    .strokeBorder(plot.fallback == nil ? ChatChartInk.color(row.id, palette: palette)
                                                  : palette.text.color, lineWidth: 2)
                            }
                        Text(verbatim: row.label).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 0) {
                            Text(verbatim: number(row.value))
                            if plot.fallback == nil {
                                Text(verbatim: share(row, in: plot)).desktopUIFont(.caption, monospacedDigit: true)
                            }
                        }
                        .lineLimit(2).layoutPriority(1)
                    }
                    .desktopUIFont(.body, weight: row.id == current ? .semibold : .regular, monospacedDigit: true)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(row.id == current ? palette.selection.background : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hover = row.id } else if hover == row.id { hover = nil }
                }
                .accessibilityLabel(Text(verbatim: description(row, in: plot)))
                .accessibilityAddTraits(context.selection.wrappedValue == row.id ? .isSelected : [])
                .accessibilityIdentifier("chat-share-row-\(row.id)")
                .help(description(row, in: plot))
            }
        }
    }

    private func interactive(_ plot: ChatSharePlot, dense: Bool) -> some View {
        let hint = L10n.text("Click to select. Use left and right arrows to inspect rows.", language: language)
        return GeometryReader { proxy in
            Canvas { graphics, size in
                if dense {
                    drawColumns(plot, in: &graphics, size: size)
                } else {
                    drawSectors(plot, in: &graphics, size: size)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case let .active(point) = phase {
                    hover = plot.hit(point, size: proxy.size)
                } else { hover = nil }
            }
            .onTapGesture { point in
                focused = true
                hover = nil
                context.selection.wrappedValue = plot.hit(point, size: proxy.size)
            }
        }
        .focusable()
        .focused($focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
            guard key.modifiers.isEmpty else { return .ignored }
            advance(plot, forward: key.key == .rightArrow)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: context.chart.title))
        .accessibilityValue(Text(verbatim: readout(plot)))
        .accessibilityHint(Text(verbatim: hint))
        .accessibilityAdjustableAction { direction in advance(plot, forward: direction == .increment) }
        .accessibilityIdentifier("chat-share-plot")
        .help(hint)
    }

    private func advance(_ plot: ChatSharePlot, forward: Bool) {
        hover = nil
        context.selection.wrappedValue = plot.adjacent(to: context.selection.wrappedValue, forward: forward)
    }

    private func drawSectors(_ plot: ChatSharePlot, in graphics: inout GraphicsContext, size: CGSize) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = min(center.x, center.y)
        let inner = radius * plot.innerRadius
        for row in plot.rows where !row.turns.isEmpty {
            let start = Angle.degrees(row.turns.lowerBound * 360 - 90)
            let end = Angle.degrees(row.turns.upperBound * 360 - 90)
            var path = Path()
            path.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: false)
            if inner > 0 {
                path.addArc(center: center, radius: inner, startAngle: end, endAngle: start, clockwise: true)
            } else {
                path.addLine(to: center)
            }
            path.closeSubpath()
            let color = ChatChartInk.color(row.id, palette: palette)
            graphics.fill(path, with: .color(color))
            if row.turns != 0..<1 {
                graphics.stroke(path, with: .color(palette.surface.color), lineWidth: palette.increased ? 2.5 : 1.5)
            }
            if current == row.id {
                var rim = Path()
                rim.addArc(center: center, radius: radius - 5, startAngle: start, endAngle: end, clockwise: false)
                graphics.stroke(rim, with: .color(palette.surface.color), lineWidth: 3)
            }
            let mid = (end.radians + start.radians) / 2
            let distance = radius * (inner > 0 ? 0.77 : 0.66)
            let diameter = typography.uiSize * 1.55
            guard (end.radians - start.radians) * distance > diameter + 3, radius - inner > diameter + 7 else { continue }
            let label = CGPoint(x: center.x + cos(mid) * distance, y: center.y + sin(mid) * distance)
            let rect = CGRect(x: label.x - diameter / 2, y: label.y - diameter / 2, width: diameter, height: diameter)
            graphics.fill(Path(ellipseIn: rect), with: .color(palette.surface.color))
            let text = Text(verbatim: String(row.id + 1)).font(typography.uiFont(.caption, weight: .semibold))
                .foregroundColor(palette.text.color)
            graphics.draw(text, at: label)
        }
    }

    // Retain the complete domain in dense plots and exports, without thousands of views.
    private func drawColumns(_ plot: ChatSharePlot, in graphics: inout GraphicsContext, size: CGSize) {
        let count = min(plot.rows.count, max(1, Int(size.width)))
        let width = size.width / CGFloat(count)
        let values = plot.rows.map(\.value)
        let low = min(0, values.min() ?? 0), high = max(0, values.max() ?? 0)
        let span = high - low
        func y(_ value: Double) -> CGFloat {
            span > 0 ? 1 + (high - value) / span * (size.height - 2) : size.height / 2
        }
        let origin = y(0)
        for i in 0..<count {
            let range = (i * values.count / count)..<((i + 1) * values.count / count)
            let top = y(max(0, values[range].max() ?? 0))
            let bottom = y(min(0, values[range].min() ?? 0))
            let rect = CGRect(x: CGFloat(i) * width, y: top, width: width > 4 ? width - 1 : width, height: bottom - top)
            graphics.fill(Path(rect), with: .color(palette.link))
        }
        graphics.fill(Path(CGRect(x: 0, y: origin - 0.5, width: size.width, height: 1)), with: .color(palette.text.color))
        if let current, let index = plot.rows.firstIndex(where: { $0.id == current }) {
            let x = (CGFloat(index) + 0.5) * size.width / CGFloat(values.count)
            let point = Path(ellipseIn: CGRect(x: x - 5, y: y(values[index]) - 5, width: 10, height: 10))
            graphics.fill(point, with: .color(palette.text.color))
            graphics.stroke(point, with: .color(palette.surface.color), lineWidth: 2)
        }
    }
}
