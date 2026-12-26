import AidesCore
import Foundation

/// Durations use instants, but a habit belongs to a civil day. Shifting each
/// instant by *its own* offset before indexing local dates avoids assuming
/// that two consecutive midnights are 86,400 seconds apart.
struct ChatTimePlot {
    struct Entry {
        let index: Int
        let series: Int
        let start, end: Date
        let day: Int
        let value: Double?

        var monday: Int { day - ((day % 7 + 7) % 7) }  // 2001-01-01 was Monday.
    }

    let entries: [Entry]
    let zone: TimeZone
    let isCalendar: Bool
    let start: Date
    let duration: Double
    let monday, weeks: Int
    let limits: ClosedRange<Double>

    init?(chart: ChatChart, visibleIndices: [Int]) {
        guard [.calendarHeatmap, .timeline, .gantt].contains(chart.kind),
              let zone = TimeZone(identifier: chart.timeZone ?? "UTC") else { return nil }
        self.zone = zone
        isCalendar = chart.kind == .calendarHeatmap
        var names: [String?] = []
        let series = chart.points.map { point in
            if let i = names.firstIndex(of: point.series) { return i }
            names.append(point.series)
            return names.count - 1
        }
        var rows: [Entry] = []
        for index in visibleIndices {
            guard chart.points.indices.contains(index), let start = chart.points[index].startDate else { return nil }
            let point = chart.points[index]
            let local = start.timeIntervalSinceReferenceDate + Double(zone.secondsFromGMT(for: start))
            rows.append(Entry(index: index, series: series[index], start: start, end: point.endDate ?? start,
                              day: Int(floor(local / 86_400)), value: point.y))
        }
        rows.sort { $0.start == $1.start ? $0.index < $1.index : $0.start < $1.start }
        guard let first = rows.first, let end = rows.map(\.end).max(),
              let earliest = rows.map(\.monday).min(), let latest = rows.map(\.monday).max() else { return nil }
        entries = rows
        monday = earliest
        weeks = (latest - earliest) / 7 + 1
        let span = end.timeIntervalSince(first.start)
        duration = max(1, span)
        start = first.start.addingTimeInterval((span - duration) / 2)
        let values = rows.compactMap(\.value)
        limits = (values.min() ?? 0)...(values.max() ?? 0)
    }

    func position(_ date: Date) -> CGFloat { date.timeIntervalSince(start) / duration }

    func next(after index: Int?, forward: Bool) -> Int {
        guard let i = entries.firstIndex(where: { $0.index == index }) else { return forward ? 0 : entries.count - 1 }
        return min(entries.count - 1, max(0, i + (forward ? 1 : -1)))
    }

    struct Viewport {
        let box: CGRect
        let zoom: CGFloat
        let offset: CGSize
        let verticalZoom: CGFloat

        init(box: CGRect, zoom: CGFloat, offset: CGSize, calendar: Bool) {
            self.box = box
            self.zoom = min(8, max(1, zoom))
            verticalZoom = calendar ? 1 : self.zoom
            self.offset = CGSize(width: min(max(0, offset.width), 1 - 1 / self.zoom),
                                 height: min(max(0, offset.height), 1 - 1 / verticalZoom))
        }

        func dragged(by drag: CGSize) -> CGSize {
            CGSize(width: offset.width - drag.width / (zoom * box.width),
                   height: offset.height - drag.height / (verticalZoom * box.height))
        }

        func x(_ position: CGFloat) -> CGFloat { box.minX + (position - offset.width) * box.width * zoom }

        func row(_ row: Int, count: Int) -> CGFloat {
            box.minY + ((CGFloat(row) + 0.5) / CGFloat(count) - offset.height) * box.height * verticalZoom
        }

        func hit(_ point: CGPoint, count: Int) -> Int? {
            guard box.contains(point) else { return nil }
            let fraction = offset.height + (point.y - box.minY) / (verticalZoom * box.height)
            return min(count - 1, Int(fraction * CGFloat(count)))
        }
    }

    /// Bound the draw and hit-test work by the viewport, even for observations
    /// millennia apart. When weeks share a column keep the peak for each
    /// weekday and retain all source rows so a user can inspect every value.
    struct CalendarGrid {
        struct Cell {
            var rows: [Int] = []
            var peak: Double?
        }

        let firstMonday: Int
        let weeksPerColumn: Int
        let columns: Int
        let lastMonday: Int
        let box: CGRect
        let cells: [Cell]

        init(plot: ChatTimePlot, view: Viewport, minimumWidth: CGFloat) {
            let span = Int(ceil(Double(plot.weeks) / view.zoom))
            let first = min(plot.weeks - span, Int((view.offset.width * Double(plot.weeks)).rounded()))
            firstMonday = plot.monday + 7 * first
            lastMonday = firstMonday + (span - 1) * 7
            let available = max(1, Int(view.box.width / max(1, minimumWidth)))
            weeksPerColumn = (span + available - 1) / available
            columns = (span + weeksPerColumn - 1) / weeksPerColumn
            box = view.box
            var cells = [Cell](repeating: Cell(), count: columns * 7)
            for (i, entry) in plot.entries.enumerated() {
                guard (firstMonday...lastMonday).contains(entry.monday), let y = entry.value else { continue }
                let index = (entry.monday - firstMonday) / (7 * weeksPerColumn) * 7 + entry.day - entry.monday
                cells[index].rows.append(i)
                cells[index].peak = max(cells[index].peak ?? y, y)
            }
            self.cells = cells
        }

        func rect(_ i: Int) -> CGRect {
            let w = box.width / CGFloat(columns), h = box.height / 7
            return CGRect(x: box.minX + CGFloat(i / 7) * w, y: box.minY + CGFloat(i % 7) * h, width: w, height: h)
        }

        func hit(_ p: CGPoint) -> Int? {
            guard box.contains(p) else { return nil }
            let col = min(columns - 1, Int((p.x - box.minX) * CGFloat(columns) / box.width))
            return col * 7 + min(6, Int((p.y - box.minY) * 7 / box.height))
        }

        func selection(at point: CGPoint, after selected: Int?, in plot: ChatTimePlot) -> Int? {
            guard let cell = hit(point) else { return nil }
            let rows = cells[cell].rows
            guard !rows.isEmpty else { return nil }
            let previous = rows.firstIndex { plot.entries[$0].index == selected } ?? -1
            return plot.entries[rows[(previous + 1) % rows.count]].index
        }

        func range(_ i: Int) -> ClosedRange<Int> {
            let first = firstMonday + i / 7 * weeksPerColumn * 7
            return (first + i % 7)...(min(lastMonday, first + (weeksPerColumn - 1) * 7) + i % 7)
        }
    }
}
