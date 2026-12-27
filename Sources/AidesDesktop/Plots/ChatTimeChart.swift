import AidesCore
import SwiftUI

struct ChatTimeChart: View {
    fileprivate typealias Viewport = ChatTimePlot.Viewport
    fileprivate typealias Grid = ChatTimePlot.CalendarGrid

    let context: ChatChartContext
    private let plot: ChatTimePlot?
    private let instant: DateFormatter
    private let day: DateFormatter
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @ViewState private var offset = CGSize.zero
    @ViewState private var hover: CGPoint?
    @ViewState private var detailHeight: CGFloat = 0
    @GestureState private var drag = CGSize.zero
    @FocusState private var focused: Bool

    init(context: ChatChartContext) {
        self.context = context
        plot = ChatTimePlot(chart: context.chart, visibleIndices: context.visibleIndices)
        instant = DateFormatter()
        instant.locale = Locale(identifier: "en_US_POSIX")
        instant.timeZone = plot?.zone
        instant.dateFormat = "yyyy-MM-dd HH:mm:ss XXX"
        day = DateFormatter()
        day.locale = instant.locale
        day.timeZone = TimeZone(secondsFromGMT: 0)
        day.dateFormat = "yyyy-MM-dd"
    }

    private var chinese: Bool { context.chinese }
    private var font: CGFloat { typography.uiSize }
    private var hint: String {
        chinese ? "单击或用方向键逐条查看，拖动平移。"
            : "Click or use the arrow keys to inspect records. Drag to pan."
    }

    var body: some View {
        if let plot {
            let height = font * (context.isExpanded ? 30 : 20)
            GeometryReader { proxy in
                let inset = min(proxy.size.width * 0.33, font * (plot.isCalendar ? 2.6 : 10))
                let box = CGRect(x: inset, y: font * 1.8, width: max(1, proxy.size.width - inset - font * 0.6),
                                 height: max(1, height - font * 6.3))
                content(plot, box: box)
            }
            .frame(height: height + max(0, detailHeight - font * 4.5))
            .environment(\.layoutDirection, .leftToRight)
            .onChange(of: context.resetID) { reset() }
            .onChange(of: context.visibleIndices) { reset() }
        } else {
            Text(chinese ? "无法显示时间，请查看数据。" : "Time unavailable. View the data below.")
                .desktopUIFont(.callout)
        }
    }

    private func reset() {
        offset = .zero
        hover = nil
    }

    private func content(_ plot: ChatTimePlot, box: CGRect) -> some View {
        let base = Viewport(box: box, zoom: context.zoom.wrappedValue, offset: offset, calendar: plot.isCalendar)
        let view = Viewport(box: box, zoom: base.zoom, offset: base.dragged(by: drag), calendar: plot.isCalendar)
        let grid = plot.isCalendar ? Grid(plot: plot, view: view, minimumWidth: max(10, font)) : nil
        let selected = context.selection.wrappedValue
        let hovered = hover.flatMap { location in
            grid?.hit(location) ?? (grid == nil ? view.hit(location, count: plot.entries.count) : nil)
        }
        let detail = readout(plot, grid: grid, hovered: hovered, selected: selected)
        return VStack(alignment: .leading, spacing: 0) {
            Canvas { graphics, _ in
                if let grid {
                    heatmap(&graphics, plot: plot, grid: grid, hovered: hovered, selected: selected)
                } else {
                    schedule(&graphics, plot: plot, view: view, hovered: hovered, selected: selected)
                }
            }
            .frame(height: box.maxY)
            .contentShape(Rectangle())
            .focusable()
            .focused($focused)
            .onContinuousHover { phase in
                if case .active(let p) = phase, drag == .zero { hover = p } else { hover = nil }
            }
            .onTapGesture { p in
                focused = true
                hover = nil
                if let grid {
                    context.selection.wrappedValue = grid.selection(at: p, after: selected, in: plot)
                } else if let row = view.hit(p, count: plot.entries.count) {
                    context.selection.wrappedValue = plot.entries[row].index
                }
            }
            .gesture(DragGesture(minimumDistance: 4)
                .updating($drag) { value, state, _ in state = value.translation }
                .onEnded { value in
                    offset = Viewport(box: box, zoom: base.zoom, offset: base.dragged(by: value.translation),
                                      calendar: plot.isCalendar).offset
                    hover = nil
                })
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
                guard key.modifiers.isEmpty else { return .ignored }
                advance(plot, forward: key.key == .rightArrow || key.key == .downArrow, view: base)
                return .handled
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: context.chart.title))
            .accessibilityValue(Text(verbatim: detail))
            .accessibilityHint(Text(verbatim: hint))
            .accessibilityAdjustableAction { direction in advance(plot, forward: direction == .increment, view: base) }
            .help(hint)
            .onChange(of: selected) { _, index in
                if let row = plot.entries.firstIndex(where: { $0.index == index }) {
                    reveal(plot, row: row, view: base)
                }
            }
            .onChange(of: base.zoom) {
                offset = base.offset
                hover = nil
                if let row = plot.entries.firstIndex(where: { $0.index == selected }) {
                    reveal(plot, row: row, view: base)
                }
            }
            Text(verbatim: detail)
                .desktopUIFont(.callout, monospacedDigit: true)
                .lineLimit(3...).fixedSize(horizontal: false, vertical: true).padding(.top, 5)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailHeight = ceil($0) }
                .help(detail).accessibilityHidden(true)
        }
    }

    private func advance(_ plot: ChatTimePlot, forward: Bool, view: Viewport) {
        let row = plot.next(after: context.selection.wrappedValue, forward: forward)
        hover = nil
        context.selection.wrappedValue = plot.entries[row].index
        reveal(plot, row: row, view: view)
    }

    private func reveal(_ plot: ChatTimePlot, row: Int, view: Viewport) {
        let entry = plot.entries[row]
        let x = plot.isCalendar ? (Double(entry.monday - plot.monday) / 7 + 0.5) / Double(plot.weeks)
            : plot.position(entry.start)
        let y = (CGFloat(row) + 0.5) / CGFloat(plot.entries.count)
        var result = view.offset
        if x < result.width || x >= result.width + 1 / view.zoom { result.width = x - 0.5 / view.zoom }
        if !plot.isCalendar, y < result.height || y >= result.height + 1 / view.zoom {
            result.height = y - 0.5 / view.zoom
        }
        offset = Viewport(box: view.box, zoom: view.zoom, offset: result, calendar: plot.isCalendar).offset
    }
}

private extension ChatTimeChart {
    func date(_ index: Int) -> String {
        day.string(from: Date(timeIntervalSinceReferenceDate: Double(index) * 86_400))
    }

    func readout(_ plot: ChatTimePlot, grid: Grid?, hovered: Int?, selected: Int?) -> String {
        if let grid {
            let cell = hovered ?? selected.flatMap { id in
                grid.cells.firstIndex { $0.rows.contains(where: { plot.entries[$0].index == id }) }
            }
            guard let cell else {
                let n = grid.weeksPerColumn
                let scope = chinese ? "每列 \(n) 周，按星期取最大值" : "Peak by weekday (\(n) wk/column)"
                let key = chinese ? "空框为无数据" : "Outline = no data"
                return "\(scope)\n\(plot.limits.lowerBound) – \(plot.limits.upperBound)\n\(key)"
            }
            let range = grid.range(cell)
            let period = date(range.lowerBound) + (range.lowerBound == range.upperBound ? "" : " – " + date(range.upperBound))
            let rows = grid.cells[cell].rows
            guard let peak = grid.cells[cell].peak, let first = rows.first else {
                return period + (chinese ? "\n无数据" : "\nNo data")
            }
            let row = rows.first { plot.entries[$0].index == selected } ?? first
            let observation = context.chart.points[plot.entries[row].index]
            let peakText = chinese ? "最大值 \(peak)（\(rows.count) 条）" : "Peak \(peak) (\(rows.count))"
            let stamp = instant.string(from: plot.entries[row].start)
            let name = context.pointName(observation.label, series: observation.series)
            let value = observation.y.map { String($0) }
            let reading = [name, value].compactMap { $0 }.joined(separator: " = ")
            let summary = rows.count > 1 ? "\(period)  \(peakText)" : nil
            return [reading, stamp, summary].compactMap { $0 }.joined(separator: "\n")
        }
        if let row = hovered ?? plot.entries.firstIndex(where: { $0.index == selected }) {
            let entry = plot.entries[row]
            let point = context.chart.points[entry.index]
            let finish = point.end == nil ? nil : instant.string(from: entry.end)
            let times = instant.string(from: entry.start) + (finish.map { " → " + $0 } ?? "")
            return [context.pointName(point.label, series: point.series), times].compactMap { $0 }.joined(separator: "\n")
        }
        let start = instant.string(from: plot.entries[0].start)
        let end = instant.string(from: plot.entries.map(\.end).max() ?? plot.start)
        return start == end ? start : start + " → " + end
    }

    func label(_ text: String) -> Text {
        Text(verbatim: text).font(typography.uiFont(.caption).monospacedDigit()).foregroundColor(palette.text.color)
    }

    func endpoints(_ graphics: inout GraphicsContext, box: CGRect, start: String, end: String) {
        func width(_ text: String) -> CGFloat {
            graphics.resolve(label(text)).measure(in: CGSize(width: 2048, height: 50)).width
        }
        // Keep both ends readable in a narrow panel. The readout retains
        // full dates, seconds and UTC offsets even when axis labels shorten.
        let sameDay = start.prefix(10) == end.prefix(10)
        let abbreviated: (String) -> String = { text in
            if text.count == 10 { return String(text.suffix(5)) }
            if sameDay { return String(text.dropFirst(11).prefix(5)) + " " + String(text.dropFirst(20)) }
            return String(text.dropFirst(5).prefix(11))
        }
        var a = start, b = end
        if width(a + "  " + b) > box.maxX {
            a = abbreviated(start)
            b = abbreviated(end)
        }
        if width(a + "  " + b) > box.maxX, start.count > 10 {
            a = String(start.dropFirst(11).prefix(8))
            b = String(end.dropFirst(11).prefix(8))
        }
        let combined = width(a + "  " + b)
        let origin = combined < box.width ? box.minX : 0
        graphics.draw(label(a), at: CGPoint(x: origin, y: 0), anchor: .topLeading)
        if combined <= box.maxX, a != b {
            graphics.draw(label(b), at: CGPoint(x: box.maxX, y: 0), anchor: .topTrailing)
        }
    }

    func heatmap(_ graphics: inout GraphicsContext, plot: ChatTimePlot, grid: Grid, hovered: Int?, selected: Int?) {
        endpoints(&graphics, box: grid.box, start: date(grid.firstMonday), end: date(grid.lastMonday + 6))
        let days = chinese ? ["一", "二", "三", "四", "五", "六", "日"] : ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        for i in 0..<7 {
            graphics.draw(label(days[i]), at: CGPoint(x: 0, y: grid.rect(i).midY), anchor: .leading)
        }
        let span = plot.limits.upperBound - plot.limits.lowerBound
        for (i, cell) in grid.cells.enumerated() {
            let rect = grid.rect(i).insetBy(dx: 1.5, dy: 1.5)
            guard rect.width > 0, rect.height > 0 else { continue }
            let path = Path(roundedRect: rect, cornerRadius: 3)
            if let value = cell.peak {
                let fraction = span == 0 ? 0.6 : (value - plot.limits.lowerBound) / span
                graphics.fill(path, with: .color(palette.link.opacity(0.25 + 0.75 * fraction)))
                let mark = label(String(value))
                if graphics.resolve(mark).measure(in: CGSize(width: 512, height: 40)).width + 6 < rect.width {
                    var badge = graphics.resolve(mark)
                    let size = badge.measure(in: rect.size)
                    let back = CGRect(x: rect.midX - size.width / 2 - 2, y: rect.midY - size.height / 2,
                                      width: size.width + 4, height: size.height)
                    graphics.fill(Path(roundedRect: back, cornerRadius: 2), with: .color(palette.surface.color))
                    badge.shading = .color(palette.text.color)
                    graphics.draw(badge, at: CGPoint(x: rect.midX, y: rect.midY))
                }
            }
            let active = hovered == i || cell.rows.contains { plot.entries[$0].index == selected }
            if active || cell.peak == nil || palette.increased {
                let color = palette.text.color.opacity(active || palette.increased ? 1 : 0.3)
                let style = StrokeStyle(lineWidth: active ? 2 : 1, dash: cell.peak == nil ? [2, 3] : [])
                graphics.stroke(path, with: .color(color), style: style)
            }
        }
    }

    func schedule(_ graphics: inout GraphicsContext, plot: ChatTimePlot, view: Viewport, hovered: Int?, selected: Int?) {
        let zero = plot.start.addingTimeInterval(view.offset.width * plot.duration)
        let end = zero.addingTimeInterval(plot.duration / view.zoom)
        endpoints(&graphics, box: view.box, start: instant.string(from: zero), end: instant.string(from: end))
        let count = plot.entries.count
        let height = view.box.height * view.verticalZoom / CGFloat(count)
        let interval = max(1, Int(ceil(font * 1.6 / height)))
        let weight = max(1, min(font, height * 0.45))
        for i in 0...4 {
            let x = view.box.minX + view.box.width * CGFloat(i) / 4
            var line = Path()
            line.move(to: CGPoint(x: x, y: view.box.minY))
            line.addLine(to: CGPoint(x: x, y: view.box.maxY))
            graphics.stroke(line, with: .color(palette.text.color.opacity(palette.increased ? 0.4 : 0.14)))
        }
        for (row, entry) in plot.entries.enumerated() {
            let y = view.row(row, count: count)
            guard y >= view.box.minY, y <= view.box.maxY else { continue }
            let active = hovered == row || entry.index == selected
            if active {
                let band = CGRect(x: 0, y: y - weight, width: view.box.maxX, height: 2 * weight)
                graphics.fill(Path(band), with: .color(palette.link.opacity(0.16)))
            }
            if row.isMultiple(of: interval) {
                let caption = context.chart.points[entry.index].label ?? ""
                let rect = CGRect(x: 0, y: y - font * 0.65, width: max(1, view.box.minX - 7), height: font * 1.3)
                graphics.draw(label(caption), in: rect)
            }
            let a = view.x(plot.position(entry.start)), b = view.x(plot.position(entry.end))
            guard b >= view.box.minX, a <= view.box.maxX else { continue }
            let ink = ChatChartInk.color(entry.series, palette: palette)
            let radius = min(font * 0.36, max(1.5, height * 0.22))
            let dot = Path(ellipseIn: CGRect(x: a - radius, y: y - radius, width: radius * 2, height: radius * 2))
            if entry.start == entry.end {
                graphics.fill(dot, with: .color(ink))
                if active { graphics.stroke(dot, with: .color(palette.text.color), lineWidth: 2) }
                continue
            }
            let left = max(a, view.box.minX), right = min(b, view.box.maxX)
            let bar = CGRect(x: left, y: y - weight / 2, width: max(1, right - left), height: weight)
            let path = Path(roundedRect: bar, cornerRadius: 2)
            if context.chart.kind == .gantt {
                graphics.fill(path, with: .color(ink.opacity(0.32)))
                let style = StrokeStyle(lineWidth: active ? 2 : 1, dash: ChatChartInk.dash(entry.series))
                graphics.stroke(path, with: .color(ink), style: style)
            } else {
                var line = Path()
                line.move(to: CGPoint(x: left, y: y))
                line.addLine(to: CGPoint(x: right, y: y))
                let style = StrokeStyle(lineWidth: active ? 3 : 2, dash: ChatChartInk.dash(entry.series))
                graphics.stroke(line, with: .color(ink), style: style)
                if a >= view.box.minX { graphics.fill(dot, with: .color(ink)) }
                if b <= view.box.maxX {
                    let ring = dot.offsetBy(dx: b - a, dy: 0)
                    graphics.stroke(ring, with: .color(ink), lineWidth: 1.5)
                }
            }
        }
    }
}
