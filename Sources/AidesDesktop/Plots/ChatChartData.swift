import AidesCore
import Foundation

/// Series numbers never change with filtering. They identify colors and line
/// styles even when two series have the same apparent caption (nil vs text).
struct ChatChartData: Sendable {
    let chart: ChatChart
    let sha256: String
    let names: [String?]
    let series: [Int]

    init(chart: ChatChart, sha256: String) {
        self.chart = chart
        self.sha256 = sha256
        var names: [String?] = []
        series = chart.points.map { point in
            if let index = names.firstIndex(of: point.series) { return index }
            names.append(point.series)
            return names.count - 1
        }
        self.names = names
    }

    @concurrent static func load(_ download: ArtifactDownload) async throws -> Self {
        guard download.format == .chart else { throw CancellationError() }
        try Task.checkCancellation()
        let chart = try ChatChart.decode(download.data)
        try Task.checkCancellation()
        return Self(chart: chart, sha256: download.sha256)
    }

    func indices(hiding hidden: Set<Int>) -> [Int] {
        hidden.isEmpty ? Array(series.indices) : series.indices.filter { !hidden.contains(series[$0]) }
    }

    /// Project the original observations, not aggregated marks, rounded labels
    /// or the current viewport. Keep source timestamps and genuine missing cells.
    func table(indices: [Int], chinese: Bool) -> ChatTable? {
        guard !indices.isEmpty, indices.allSatisfy(chart.points.indices.contains) else { return nil }
        var columns = [chart.sample ? (chinese ? "示例行" : "Sample row") : (chinese ? "原始行" : "Source row")]
        var rows = indices.map { [ComponentJSON.number(Double($0 + 1))] }
        func add(_ title: String, _ value: (ChatChart.Point) -> ComponentJSON?) {
            for (row, index) in indices.enumerated() {
                rows[row].append(value(chart.points[index]) ?? .null)
            }
            columns.append(title)
        }
        func has<T>(_ field: KeyPath<ChatChart.Point, T?>) -> Bool {
            chart.points.contains { $0[keyPath: field] != nil }
        }
        if has(\.series) {
            add(chinese ? "系列" : "Series") { $0.series.map(ComponentJSON.string) }
        }
        func heading(_ english: String, _ translated: String, source: String?) -> String {
            let title = chinese ? translated : english
            guard let source, source.caseInsensitiveCompare(english) != .orderedSame,
                  source != translated else { return title }
            return title + " · " + source
        }
        let numericX = has(\.x)
        if has(\.label) {
            // Follow the host's field roles. An interval uses time on X
            // and an event name on Y. A heatmap's label is independent of both.
            let labelSource: String? = switch chart.kind {
            case .timeline, .gantt: chart.yLabel
            case .line, .area: numericX ? nil : chart.xLabel
            case .bar, .horizontalBar, .stackedBar, .pie, .donut: chart.xLabel
            case .calendarHeatmap, .map, .route, .histogram, .boxPlot, .scatter, .function, .parametric: nil
            }
            add(heading("Label", "标签", source: labelSource)) { $0.label.map(ComponentJSON.string) }
        }
        if numericX {
            add("X" + (chart.xLabel.map { " · " + $0 } ?? "")) { $0.x.map(ComponentJSON.number) }
        }
        if has(\.start) {
            add(heading("Start", "开始", source: chart.xLabel)) { $0.start.map(ComponentJSON.string) }
        }
        if has(\.end) {
            add(chinese ? "结束" : "End") { $0.end.map(ComponentJSON.string) }
        }
        if has(\.latitude) {
            add(heading("Latitude", "纬度", source: chart.yLabel)) { $0.latitude.map(ComponentJSON.number) }
            add(heading("Longitude", "经度", source: chart.xLabel)) { $0.longitude.map(ComponentJSON.number) }
        }
        if has(\.y) || chart.kind == .line || chart.kind == .area {
            let label = chart.yLabel.map { " · " + $0 } ?? ""
            let unit = chart.unit.map { " (" + $0 + ")" } ?? ""
            add("Y" + label + unit) { $0.y.map(ComponentJSON.number) }
        }
        if has(\.move) {
            add(chinese ? "新段" : "New segment") { $0.move.map(ComponentJSON.bool) }
        }
        return ChatTable(chartColumns: columns, rows: rows)
    }

    @concurrent func projectedRows(_ indices: [Int], chinese: Bool) async throws -> ChatTable {
        try Task.checkCancellation()
        guard let result = table(indices: indices, chinese: chinese) else { throw CancellationError() }
        try Task.checkCancellation()
        return result
    }

    @concurrent func csv(_ indices: [Int], chinese: Bool) async throws -> Data {
        let table = try await projectedRows(indices, chinese: chinese)
        return Data(table.csv(indices: Array(table.rows.indices)).utf8)
    }
}

/// Changing series must neither select a different point nor leave an empty
/// chart with no discoverable way to bring the last series back.
struct ChatChartFilter: Equatable {
    private(set) var hidden: Set<Int> = []
    var selected: Int?
    var zoom = 1.0
    private(set) var resetID = 0

    mutating func toggle(_ index: Int, in data: ChatChartData) {
        guard data.names.indices.contains(index) else { return }
        if !hidden.contains(index) {
            guard hidden.count + 1 < data.names.count else { return }
            hidden.insert(index)
        } else {
            hidden.remove(index)
        }
        if let selected, !data.series.indices.contains(selected) || hidden.contains(data.series[selected]) {
            self.selected = nil
        }
    }

    mutating func reset() {
        hidden.removeAll()
        selected = nil
        zoom = 1
        resetID += 1
    }
}
