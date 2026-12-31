import AidesCore
import SwiftUI

/// Only draw the validated artifact. MapKit tiles can disclose the camera
/// region, so Apple search, directions and location stay on their existing
/// authenticated, short-lived ChatMapSurface path.
struct ChatMapChart: View {
    let context: ChatChartContext
    private let plot: ChatMapPlot?
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @ViewState private var pan = CGSize.zero
    @ViewState private var hover: Int?
    @GestureState private var drag = CGSize.zero
    @GestureState private var magnification = 1.0
    @FocusState private var focused: Bool

    init(context: ChatChartContext) {
        self.context = context
        plot = ChatMapPlot(chart: context.chart, visibleIndices: context.visibleIndices)
    }

    private var language: AppLanguage { context.language }
    private var route: Bool { context.chart.kind == .route }
    private var hint: String {
        L10n.text("Drag to pan. Click a marker or use left and right arrows to select a place. Shift and arrows pan.", language: language)
    }

    private var readout: String {
        if let index = hover ?? context.selection.wrappedValue,
           let pin = plot?.pins.first(where: { $0.index == index }) {
            let name = context.pointName(pin.name, series: context.chart.points[index].series) ?? pin.name
            return "\(index + 1)  \(name)\n\(context.number(pin.coordinate.latitude))°, \(context.number(pin.coordinate.longitude))°"
        }
        let count = context.visibleIndices.count
        return L10n.plural("plot.places", count: count, language: language)
    }

    var body: some View {
        if let plot {
            VStack(alignment: .leading, spacing: 6) {
                GeometryReader { proxy in
                    interactive(plot, size: proxy.size)
                }
                .frame(height: max(210, typography.uiSize * (context.isExpanded ? 28 : 16)))
                Text(verbatim: readout).desktopUIFont(.callout, monospacedDigit: true)
                    .lineLimit(2...).help(readout).accessibilityHidden(true)
                if route {
                    ForEach(plot.groups.indices, id: \.self) { series in
                        if let first = plot.groups[series].first {
                            let name = context.chart.points[first.index].series
                            let stops = itinerary(plot.groups[series])
                            VStack(alignment: .leading, spacing: 2) {
                                if let name { Text(verbatim: name).desktopUIFont(.callout).foregroundStyle(palette.secondary.color) }
                                Text(verbatim: stops).desktopUIFont(.body).fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                Text(verbatim: route
                     ? (L10n.text("This offline map connects stops in the supplied order with straight lines. Do not use for navigation.", language: language))
                     : (L10n.text("Marker numbers on this offline map match source rows.", language: language)))
                    .desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .environment(\.layoutDirection, .leftToRight)
            .privacySensitive()
        } else {
            Text(L10n.text("Places unavailable. View the data below.", language: language))
                .desktopUIFont(.callout)
        }
    }

    /// Keep large routes readable. Following a stop with keys or the table
    /// walks the window through the ordered original rows of this series.
    private func itinerary(_ pins: [ChatMapPlot.Pin]) -> String {
        let index = pins.firstIndex { $0.index == context.selection.wrappedValue } ?? 0
        let start = max(0, min(pins.count - 5, index - 2))
        let end = min(pins.count, start + 5)
        let text = pins[start..<end].map { "\($0.index + 1)  \($0.name)" }.joined(separator: " → ")
        return (start == 0 ? "" : "… → ") + text + (end == pins.count ? "" : " → …")
    }

    private func interactive(_ plot: ChatMapPlot, size: CGSize) -> some View {
        // Projection already leaves 18 pt at each edge. Add space for
        // large interface fonts and multi-digit source-row numbers.
        let digits = CGFloat(String(context.chart.points.count).count)
        let margin = max(18, ceil((typography.uiSize - 2) * max(0.7, 0.35 * digits)) + 10)
        let inset = min(margin - 18, min(size.width, size.height) / 4)
        let box = CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset)
        let scale = context.zoom.wrappedValue * magnification
        let base = ChatMapPlot.Viewport(plot: plot, box: box, zoom: scale, pan: pan)
        let view = ChatMapPlot.Viewport(plot: plot, box: box, zoom: scale, pan: base.dragged(drag, plot: plot))
        let selected = hover ?? context.selection.wrappedValue
        return Canvas { graphics, _ in
            drawGrid(&graphics, view: view, plot: plot, selected: selected, margin: margin)
            drawPins(&graphics, plot: plot, view: view, selected: selected)
        }
        .background(palette.link.opacity(0.045))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .contentShape(Rectangle())
        .focusable().focused($focused)
        .onContinuousHover { phase in
            if case .active(let location) = phase, drag == .zero {
                hover = view.nearest(location, in: plot)
            } else { hover = nil }
        }
        .onTapGesture { location in
            focused = true
            hover = nil
            context.selection.wrappedValue = view.nearest(location, in: plot)
        }
        .gesture(DragGesture(minimumDistance: 3)
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { value in pan = base.dragged(value.translation, plot: plot); hover = nil })
        .simultaneousGesture(MagnifyGesture()
            .updating($magnification) { value, state, _ in state = value.magnification }
            .onEnded { value in
                context.zoom.wrappedValue = min(8, max(1, context.zoom.wrappedValue * value.magnification))
                hover = nil
            })
        .onChartFocus(context, box: box, scale: scale) { row, reset in
            hover = nil
            let viewport = reset ? ChatMapPlot.Viewport(plot: plot, box: box, zoom: scale, pan: .zero) : base
            pan = viewport.revealing(row, in: plot)
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
            if key.modifiers == .shift {
                let dx: CGFloat = key.key == .leftArrow ? -1 : key.key == .rightArrow ? 1 : 0
                let dy: CGFloat = key.key == .upArrow ? -1 : key.key == .downArrow ? 1 : 0
                pan = base.dragged(CGSize(width: dx * box.width / 8, height: dy * box.height / 8), plot: plot)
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
        .accessibilityIdentifier("chat-chart-map")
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

extension ChatMapPlot.Viewport {
    func revealing(_ row: Int?, in plot: ChatMapPlot) -> CGSize {
        guard let row, let pin = plot.pins.first(where: { $0.index == row }) else {
            return dragged(.zero, plot: plot)
        }
        let point = position(pin)
        guard !box.insetBy(dx: 17, dy: 17).contains(point) else { return dragged(.zero, plot: plot) }
        return dragged(CGSize(width: box.midX - point.x, height: box.midY - point.y), plot: plot)
    }
}

private extension ChatMapChart {
    func drawGrid(_ graphics: inout GraphicsContext, view: ChatMapPlot.Viewport,
                  plot: ChatMapPlot, selected: Int?, margin: CGFloat) {
        let box = view.box
        let seam = plot.seam
        // Leave the foreground pin badges unobstructed. Dense maps draw
        // only one numbered badge, so layout is bounded to 64 exclusions.
        var occupied = [CGRect]()
        for pin in plot.pins where plot.pins.count <= 64 || pin.index == selected {
            let point = view.position(pin)
            guard box.contains(point) else { continue }
            occupied.append(CGRect(x: point.x - margin, y: point.y - margin,
                                   width: margin * 2, height: margin * 2))
        }
        let font = typography.uiFont(.caption).monospacedDigit()
        let ink = palette.text.color
        let west = max(seam, view.center.x - box.width / (2 * view.scale.width))
        let east = min(seam + 360, view.center.x + box.width / (2 * view.scale.width))
        let north = min(90, view.center.y + box.height / (2 * view.scale.height))
        let south = max(-90, view.center.y - box.height / (2 * view.scale.height))
        let low = view.screen(CGPoint(x: west, y: south))
        let high = view.screen(CGPoint(x: east, y: north))
        var grid = Path()
        func ticks(_ lower: Double, _ upper: Double, _ spacing: CGFloat) -> [Double] {
            let unit = pow(10.0, floor(log10(spacing)))
            let step = unit * ([1.0, 2, 5].first { unit * $0 >= spacing } ?? 10)
            return Array(stride(from: ceil(lower / step) * step, through: upper, by: step))
        }
        func label(_ value: Double, latitude: Bool) -> GraphicsContext.ResolvedText {
            let suffix = latitude ? (value >= 0 ? "N" : "S") : (value >= 0 ? "E" : "W")
            let number = abs(value).formatted(.number.locale(language.locale).precision(.fractionLength(0...7)))
            return graphics.resolve(Text(verbatim: number + "°" + suffix).font(font).foregroundColor(ink))
        }
        func place(_ mark: GraphicsContext.ResolvedText, origins: [CGPoint]) {
            let size = mark.measure(in: box.size)
            for origin in origins {
                let rect = CGRect(origin: origin, size: size)
                guard box.contains(rect), !occupied.contains(where: { $0.intersects(rect) }) else { continue }
                graphics.draw(mark, at: origin, anchor: .topLeading)
                occupied.append(rect.insetBy(dx: -4, dy: -2))
                return
            }
        }
        let northMark = graphics.resolve(Text(verbatim: L10n.text("↑ N", id: "plot.north", language: language)).font(font.bold()).foregroundColor(ink))
        let width = northMark.measure(in: box.size).width
        place(northMark, origins: [CGPoint(x: box.maxX - width - 8, y: box.minY + 6),
                                   CGPoint(x: box.maxX - width - 8 - 2 * margin, y: box.minY + 6),
                                   CGPoint(x: box.minX + 8, y: box.minY + 6)])
        for lon in ticks(west, east, typography.uiSize * 7 / view.scale.width) {
            let x = view.screen(CGPoint(x: lon, y: 0)).x
            grid.move(to: CGPoint(x: x, y: low.y))
            grid.addLine(to: CGPoint(x: x, y: high.y))
            let mark = label(lon > 180 ? lon - 360 : lon, latitude: false)
            let size = mark.measure(in: box.size)
            let y = box.maxY - 5 - size.height
            place(mark, origins: [CGPoint(x: x + 3, y: y), CGPoint(x: x - size.width - 3, y: y)])
        }
        for lat in ticks(south, north, typography.uiSize * 4 / view.scale.height) {
            let y = view.screen(CGPoint(x: 0, y: lat)).y
            grid.move(to: CGPoint(x: low.x, y: y))
            grid.addLine(to: CGPoint(x: high.x, y: y))
            if y > box.minY + typography.uiSize + 10 && y < box.maxY - typography.uiSize - 12 {
                let mark = label(lat, latitude: true)
                let height = mark.measure(in: box.size).height
                place(mark, origins: [CGPoint(x: box.minX + 6, y: y - 3 - height),
                                      CGPoint(x: box.minX + 6, y: y + 3)])
            }
        }
        graphics.stroke(grid, with: .color(ink.opacity(palette.increased ? 0.36 : 0.15)))
    }

    func drawPins(_ graphics: inout GraphicsContext, plot: ChatMapPlot,
                  view: ChatMapPlot.Viewport, selected: Int?) {
        let surface = palette.surface.color
        let font = typography.uiFont(.caption, weight: .semibold).monospacedDigit()
        var occupied = [CGRect]()
        if route {
            for (id, pins) in plot.groups.enumerated() where pins.count > 1 {
                let path = CGMutablePath()
                path.move(to: view.position(pins[0]))
                for (a, b) in zip(pins, pins.dropFirst()) {
                    for (part, segment) in plot.segments(from: a, to: b).enumerated() {
                        if part > 0 { path.move(to: view.screen(segment.0)) }
                        path.addLine(to: view.screen(segment.1))
                    }
                }
                let style = StrokeStyle(lineWidth: palette.increased ? 4 : 2.5, lineCap: .round,
                                        lineJoin: .round, dash: ChatChartInk.dash(id))
                graphics.stroke(Path(path), with: .color(ChatChartInk.color(id, palette: palette)), style: style)
            }
        }

        for (id, pins) in plot.groups.enumerated() where !pins.isEmpty {
            let ink = ChatChartInk.color(id, palette: palette)
            let dots = CGMutablePath()
            for pin in pins where pin.index != selected {
                let p = view.position(pin)
                guard view.box.contains(p) else { continue }
                dots.addEllipse(in: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
            }
            graphics.fill(Path(dots), with: .color(ink))
            graphics.stroke(Path(dots), with: .color(surface), lineWidth: 1)
        }

        func badge(_ pin: ChatMapPlot.Pin, active: Bool) {
            let p = view.position(pin)
            guard view.box.contains(p) else { return }
            let ink = ChatChartInk.color(pin.series, palette: palette)
            let label = graphics.resolve(Text(verbatim: String(pin.index + 1)).font(font).foregroundColor(ink))
            let size = label.measure(in: view.box.size)
            let radius = max(size.width, size.height) / 2 + 4
            let rect = CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2)
            if !active, occupied.contains(where: { $0.intersects(rect) }) { return }
            occupied.append(rect.insetBy(dx: -3, dy: -3))
            graphics.fill(Path(ellipseIn: rect), with: .color(surface))
            graphics.stroke(Path(ellipseIn: rect), with: .color(ink), lineWidth: active ? 3 : 1.5)
            if active {
                graphics.stroke(Path(ellipseIn: rect.insetBy(dx: -4, dy: -4)), with: .color(ink), lineWidth: 1.5)
            }
            graphics.draw(label, at: p)
        }
        if let pin = plot.pins.first(where: { $0.index == selected }) { badge(pin, active: true) }
        if plot.pins.count <= 64 {
            for pin in plot.pins where pin.index != selected { badge(pin, active: false) }
        }
    }
}
