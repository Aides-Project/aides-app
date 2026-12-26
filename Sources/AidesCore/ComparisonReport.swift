import Foundation

/// Native comparisons have one source of truth. Only fields reviewed for
/// the selected host operation can become columns, chart points or links.
package struct ComparisonReport: Sendable {
    package enum Source: String, Sendable {
        case worldbank, sec, toggl

        package init?(operation: ComponentJSON) {
            guard operation["id"] == .string("compare"), let execution = operation["execution"],
                  execution["adapter"] == .string("host"), execution["version"]?.intValue == 1,
                  execution["capability"] == .string("service"), execution["action"] == .string("read"),
                  let name = execution["profile"]?["id"]?.stringValue else { return nil }
            if name == "toggl" {
                guard operation["connection"] == .string(name),
                      operation["availability"] == .array([.string("view")]),
                      operation["resources"]?.arrayValue?.count == 1 else { return nil }
            }
            self.init(rawValue: name)
        }

        package var key: String { self == .sec ? "facts" : "items" }
        package var columns: [String] {
            switch self {
            case .toggl:
                ["id", "start", "stop", "seconds", "description", "tags", "workspace", "project"]
            case .worldbank:
                ["year", "economy", "indicator", "value", "unit", "yoy", "points"]
            case .sec:
                ["year", "metric", "value", "unit", "cik", "name", "taxonomy", "tag", "kind", "start", "end",
                 "fy", "fp", "form", "filed", "accession", "url", "basis", "status", "retrieved"]
            }
        }

        package var metadata: [String] {
            switch self {
            case .worldbank: ["source", "updated", "retrieved", "url", "license", "attribution", "coverage", "common", "definitions"]
            case .sec: ["source", "retrieved", "status"]
            case .toggl: ["source"]
            }
        }
    }

    package let source: Source
    package let result: ComponentJSON
    package let rows: [ComponentJSON]

    package init?(source: Source, result: ComponentJSON, resources: [String] = []) {
        guard let rows = result[source.key]?.arrayValue, (1...512).contains(rows.count),
              result["partial"] != .bool(true),
              rows.allSatisfy({ $0.objectValue != nil }),
              let size = try? JSONEncoder().encode(result).count, size <= 1 << 20 else { return nil }
        if source == .toggl {
            guard Self.closedEntries(rows, resources: resources) else { return nil }
            self.result = .object(["items": .array(rows), "source": .string("Toggl Track")])
        } else {
            self.result = result
        }
        self.source = source
        self.rows = rows
    }

    /// One approved remote project only. Its ID is supplied by the current
    /// connector on both peers, never inferred from the first returned entry.
    private static func closedEntries(_ rows: [ComponentJSON], resources: [String]) -> Bool {
        guard rows.count <= 64, resources.count == 1, let resource = resources.first else { return false }
        let fields = Set(Source.toggl.columns)
        var seen = Set<String>()
        func identifier(_ text: String, minimum: Int) -> Bool {
            guard let n = Int(text), (minimum...9_007_199_254_740_991).contains(n) else { return false }
            return text == String(n)
        }
        for row in rows {
            guard let values = row.objectValue, Set(values.keys) == fields,
                  let id = row["id"]?.stringValue, identifier(id, minimum: 1), seen.insert(id).inserted,
                  let workspace = row["workspace"]?.stringValue, identifier(workspace, minimum: 1),
                  let project = row["project"]?.stringValue, identifier(project, minimum: 0),
                  resource == workspace + "-" + project,
                  let start = row["start"]?.stringValue, let begun = try? Date(start, strategy: .iso8601),
                  let stop = row["stop"]?.stringValue, let ended = try? Date(stop, strategy: .iso8601),
                  let seconds = row["seconds"]?.intValue, (0...366 * 86400).contains(seconds),
                  // The provider permits fractional timestamps. The approved
                  // adapter projects them at second resolution.
                  ended >= begun, abs(ended.timeIntervalSince(begun) - Double(seconds)) <= 1,
                  let description = row["description"]?.stringValue, description.utf8.count <= 2048,
                  let tags = row["tags"]?.stringValue, tags.utf8.count <= 1150,
                  !description.utf8.contains(0), !tags.utf8.contains(0) else { return false }
        }
        return true
    }

    /// The SEC reports decimal strings. Keep their complete spelling (including
    /// trailing zeros); a floating-point conversion is only used to lay out marks.
    private static func decimal(_ text: String) -> Double? {
        guard text.utf8.count <= 80,
              text.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/) != nil,
              let value = Double(text), value.isFinite else { return nil }
        return value
    }

    private static func field(_ value: ComponentJSON?, decimal: Bool = false) -> String? {
        switch value {
        case .none, .null: return ""
        case .number(let n) where n.isFinite: return ChatTable.text(.number(n))
        case .string(let text):
            guard text.utf8.count <= 32_768, !text.utf8.contains(0) else { return nil }
            if decimal, Self.decimal(text) != nil { return text }
            // Quote every text field and make a dangerous leading character
            // literal even in editors that trim spaces, BOMs or apostrophes.
            let scalars = text.unicodeScalars
            let leading = scalars.prefix {
                $0.properties.isWhitespace || $0.properties.isDefaultIgnorableCodePoint ||
                    $0.properties.generalCategory == .control || $0 == "'"
            }
            let hazard = leading.contains { $0.properties.generalCategory == .control } ||
                scalars.dropFirst(leading.count).first.map { "=+-@＝＋－＠".unicodeScalars.contains($0) } == true
            let safe = (hazard ? "[text] " : "") + text
            return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        default: return nil
        }
    }

    /// Formula protection also applies to metadata. Preserve a rectangular
    /// file even if an entire numeric column is missing. Never truncate.
    package func csv() -> Data? {
        let metadata = source.metadata
        let header = source.columns + metadata.map { source == .sec ? "report_" + $0 : $0 }
        var data = Data((header.joined(separator: ",") + "\r\n").utf8)
        let suffix = metadata.compactMap { key in
            Self.field(source == .sec && key == "source" ? .string("SEC EDGAR") : result[key])
        }
        guard suffix.count == metadata.count else { return nil }
        for row in rows {
            let fields = source.columns.compactMap { key in
                Self.field(row[key], decimal: key == "value")
            }
            guard fields.count == source.columns.count else { return nil }
            data.append(contentsOf: ((fields + suffix).joined(separator: ",") + "\r\n").utf8)
            guard data.count <= 4 << 20 else { return nil }
        }
        return data
    }

    /// Never infer a destination from a company name or a model-supplied URL.
    package static func filing(_ row: ComponentJSON) -> URL? {
        guard let cik = row["cik"]?.stringValue, cik.wholeMatch(of: /[0-9]{1,10}/) != nil,
              let number = Int(cik), number > 0,
              let accession = row["accession"]?.stringValue,
              accession.wholeMatch(of: /[0-9]{10}-[0-9]{2}-[0-9]{6}/) != nil,
              let raw = row["url"]?.stringValue else { return nil }
        let file = accession.replacingOccurrences(of: "-", with: "") + "/" + accession + "-index.htm"
        let root = "https://www.sec.gov/Archives/edgar/data/"
        guard raw == root + String(number) + "/" + file || raw == root + cik + "/" + file else { return nil }
        return URL(string: raw)
    }

    package var indicatorLinks: [URL] {
        guard source == .worldbank, let raw = result["url"]?.stringValue else { return [] }
        let prefix = "https://data.worldbank.org/indicator/"
        return raw.split(separator: "\n").prefix(3).compactMap { value in
            guard value.hasPrefix(prefix),
                  let match = value.dropFirst(prefix.count).wholeMatch(
                    of: /([A-Z0-9._-]{1,80})\?locations=[A-Z0-9]{2}(?:-[A-Z0-9]{2}){0,2}/),
                  rows.contains(where: { $0["indicator"] == .string(String(match.1)) }) else { return nil }
            return URL(string: String(value))
        }
    }
}

extension ComparisonReport {
    package struct Trend: Sendable {
        package let chart: ChatChart
        /// Indices in the original report. Synthesized gap years have no row.
        package let indices: [Int?]
    }

    private struct Axis: Hashable {
        let subject, unit: String
    }
    private struct Observation {
        let row: Int
        let value: Double?
    }

    /// Years are categorical points in chronological order, including
    /// unreported years. Never join across an absent year or unlike units.
    package func trends(yearLabel: String, valueLabel: String) -> [Trend] {
        guard source != .toggl else { return [] }
        var axes = [Axis]()
        var groups = [Axis: [String: [Int: Observation]]]()
        let units = Set(rows.compactMap { $0["unit"]?.stringValue }.filter { !$0.isEmpty })
        for (index, row) in rows.enumerated() {
            let subject = row[source == .sec ? "cik" : "indicator"]?.stringValue
            let series = row[source == .sec ? "metric" : "economy"]?.stringValue
            // A filing with no verified fiscal year remains in the source
            // table; it cannot suppress independently verified years.
            if source == .sec, row["year"] == .string(""), row["value"] == nil { continue }
            guard let subject, !subject.isEmpty, let series, !series.isEmpty,
                  let year = row["year"]?.intValue ?? row["year"]?.stringValue.flatMap(Int.init),
                  (1000...9999).contains(year) else { return [] }
            var unit = row["unit"]?.stringValue ?? ""
            if source == .sec, unit.isEmpty, row["value"] == nil, units.count == 1 {
                // Locate a gap in the sole axis. Never add a unit to raw rows.
                unit = units.first ?? ""
            }
            let axis = Axis(subject: subject, unit: unit)
            let value: Double?
            switch row["value"] {
            case .none, .null: value = nil
            case .number(let n) where n.isFinite: value = n
            case .string(let text):
                guard let n = Self.decimal(text) else { return [] }
                value = n
            default: return []
            }
            if unit.isEmpty {
                if value != nil { return [] }
                continue
            }
            if groups[axis] == nil { axes.append(axis) }
            guard axes.count <= 8, groups[axis]?[series]?[year] == nil else { return [] }
            groups[axis, default: [:]][series, default: [:]][year] = Observation(row: index, value: value)
        }
        var trends = [Trend]()
        for axis in axes {
            guard let group = groups[axis], group.count <= ChatChart.maxSeries else { return [] }
            let years = group.values.flatMap(\.keys)
            let values = group.values.flatMap(\.values).compactMap(\.value)
            guard let start = years.min(), let end = years.max(), end - start < 512 else { return [] }
            guard let maximum = values.map({ abs($0) }).max() else { continue }
            // The rich-message renderer caps plot coordinates at 1e12.
            // Scale only the display and disclose the factor in the legend.
            var scale = 1.0, power = 0
            while maximum / scale > 1e12 {
                scale *= 1000
                power += 3
            }
            let unit = power == 0 ? axis.unit : "×10^\(power) " + axis.unit
            var points = [ChatChart.Point](), indices = [Int?]()
            let series = group.keys.sorted()
            for year in start...end {
                for name in series {
                    let observation = group[name]?[year]
                    let y = observation?.value.map { $0 / scale }
                    points.append(.init(label: String(year), series: name, y: y))
                    indices.append(observation?.row)
                }
            }
            let title = source == .sec ? "SEC EDGAR · CIK " + axis.subject : axis.subject
            guard let chart = try? ChatChart(kind: .line, title: title, unit: unit,
                                             xLabel: yearLabel, yLabel: valueLabel, points: points) else { return [] }
            trends.append(Trend(chart: chart, indices: indices))
        }
        return trends
    }
}
