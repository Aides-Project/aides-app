import AidesCore
import Foundation

/// Only complete host-read tables are eligible. Never reconstruct omitted
/// fields, complete a truncated result, or use model values as observations.
struct VerifiedReplyTable: Sendable {
    let columns: [String]
    let rows: [[String]]
    /// Component storage has native scalar types. CSV has no such schema.
    let storageTypes: String?

    init?(csv: String) {
        guard let text = try? FilePreviewHost.plainText(Data(csv.utf8)),
              let parsed = try? FilePreviewHost.table(text, separator: ","),
              let values = parsed["rows"]?.arrayValue,
              let columns = values.first?.strings else { return nil }
        self.init(columns: columns, rows: values.dropFirst().map(\.strings), allowSamples: true)
    }

    init?(storage: CJ) {
        guard storage["partial"] == nil || storage["partial"] == .bool(false) else { return nil }
        let fields: [String]
        let values: [CJ]
        if let groups = storage["groups"]?.arrayValue {
            guard let total = storage["total"]?.intValue, (0...Int(Int32.max)).contains(total),
                  groups.count <= 500 else { return nil }
            var counted = 0
            for group in groups {
                guard let count = group["total"]?.intValue, (0...total).contains(count) else { return nil }
                counted += count
            }
            guard counted == total else { return nil }
            fields = ["key", "sum"]
            values = groups
        } else {
            guard let items = storage["items"]?.arrayValue, storage["total"]?.intValue == items.count,
                  let first = items.first?.objectValue else { return nil }
            // Internal record identifiers and version pins have no display purpose.
            let keys = Set(first.keys).subtracting(["id", "version"])
            guard items.allSatisfy({ Set($0.objectValue?.keys.map { $0 } ?? []).subtracting(["id","version"]) == keys })
            else { return nil }
            fields = keys.sorted()
            values = items
        }
        var types = ""
        var rows = [[String]]()
        for row in values {
            var result = [String]()
            for key in fields {
                switch row[key] {
                case .number(let n) where n.isFinite: result.append(String(n)); types.append("n")
                case .string(let value): result.append(value); types.append("s")
                case .null: result.append(""); types.append("-")
                default: return nil
                }
            }
            rows.append(result)
        }
        self.init(columns: fields, rows: rows, storageTypes: types)
    }

    private init?(columns: [String], rows: [[String]], allowSamples: Bool = false, storageTypes: String? = nil) {
        guard (1...24).contains(columns.count), Set(columns).count == columns.count,
              columns.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 }),
              !rows.isEmpty, rows.count <= MessagePresentationLimits.maxTableCells / columns.count,
              rows.allSatisfy({ $0.count == columns.count }),
              columns.count > 1 || (allowSamples && rows.allSatisfy { Self.number($0[0]) != nil }),
              ([columns] + rows).allSatisfy({ $0.allSatisfy(Self.safeCell) }) else { return nil }
        self.columns = columns
        self.rows = rows
        self.storageTypes = storageTypes
    }

    private static func safeCell(_ value: String) -> Bool {
        guard value.utf8.count <= 4096, value.unicodeScalars.allSatisfy({
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }) else { return false }
        let text = value.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        // Quoting alone does not disarm formulas when opened in spreadsheet apps.
        if let first = text.first, "=+-@".contains(first) { return number(text) != nil }
        return true
    }

    private static func number(_ text: String) -> Double? {
        guard !text.isEmpty, text.utf8.count <= 64, text.utf8.allSatisfy({ (48...57).contains($0) ||
            [43, 45, 46, 69, 101].contains($0) }), let n = Double(text), n.isFinite, abs(n) <= 1e12 else { return nil }
        // A nonzero mantissa can underflow to 0.0 in Double conversion.
        if n == 0, text.prefix(while: { $0 != "e" && $0 != "E" }).contains(where: { ("1"..."9").contains($0) }) {
            return nil
        }
        return n
    }

    var csv: Data {
        let lines = ([columns] + rows).map { row in
            row.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",")
        }
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    /// Use only column selectors and shape from the proposal. In particular,
    /// a title, unit or series name supplied by a model cannot assert provenance.
    func chart(_ proposal: CJ) -> CJ? {
        guard let fields = proposal.objectValue,
              Set(fields.keys).isSubset(of: ["kind", "title", "xLabel", "yLabel", "unit", "timeZone"]),
              let kind = proposal["kind"]?.stringValue,
              rows.count <= ChatChart.maxPoints else { return nil }
        if kind == "map" || kind == "route" { return geography(kind, fields: fields) }
        if Self.analysisKinds.contains(kind), let shape = ChatChart.Kind(rawValue: kind) {
            return analysis(shape, fields: fields)
        }
        guard ["line","area","bar","horizontalBar","stackedBar","pie","donut"].contains(kind) else { return nil }
        let numeric = columns.indices.filter { index in
            rows.contains { !$0[index].isEmpty } && rows.allSatisfy { $0[index].isEmpty || Self.number($0[index]) != nil }
        }
        let labels = columns.indices.filter { !numeric.contains($0) }
        let x: Int
        let y: Int
        if let name = proposal["xLabel"]?.stringValue, let index = columns.firstIndex(of: name) {
            x = index
        } else if proposal["xLabel"] == nil, let index = labels.first {
            x = index
        } else { return nil }
        if let name = proposal["yLabel"]?.stringValue, let index = columns.firstIndex(of: name),
           numeric.contains(index), index != x { y = index }
        else if proposal["yLabel"] == nil, numeric.count == 1, let index = numeric.first, index != x { y = index }
        else { return nil }
        let extra = labels.filter { $0 != x }
        guard extra.count <= 1, extra.isEmpty || !["pie","donut"].contains(kind) else { return nil }
        var points = [CJ](), seen = Set<[String]>(), series = Set<String>()
        for row in rows {
            let label = row[x]
            guard !label.isEmpty, label.utf8.count <= 128 else { return nil }
            var point: [String: CJ] = ["label": .string(label)]
            var key = [label]
            if let column = extra.first {
                let name = row[column]
                guard !name.isEmpty, name.utf8.count <= 64 else { return nil }
                series.insert(name)
                guard series.count <= 8 else { return nil }
                point["series"] = .string(name)
                key.append(name)
            }
            guard seen.insert(key).inserted else { return nil }
            if let value = Self.number(row[y]) {
                point["y"] = .number(value)
            } else if !["line","area"].contains(kind) { return nil }
            points.append(.object(point))
        }
        return .object(["kind": .string(kind), "title": .string(columns[y] + " · " + columns[x]),
                        "xLabel": .string(columns[x]), "yLabel": .string(columns[y]),
                        "sample": .bool(false), "points": .array(points)])
    }

    static let analysisKinds: Set<String> = ["histogram", "boxPlot", "scatter", "timeline", "gantt", "calendarHeatmap"]

    /// Metadata as well as observations comes from the selected document.
    /// A model may select numeric columns by their exact names, never add a
    /// timestamp, unit, label, sample, series, zone or aggregate.
    private func analysis(_ kind: ChatChart.Kind, fields: [String: CJ]) -> CJ? {
        let schedule = [.timeline, .gantt, .calendarHeatmap].contains(kind)
        let heat = kind == .calendarHeatmap
        let names = columns.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard Set(names).count == names.count, !names.contains("") else { return nil }
        func role(_ aliases: Set<String>) -> [Int] {
            names.indices.filter { aliases.contains(names[$0]) }
        }
        let series = role(["series", "group", "系列", "分组"])
        let labels = role(["label", "name", "event", "task", "名称", "标签", "事件", "任务"])
        let starts = role(["start", "time", "date", "timestamp", "开始", "开始时间", "时间", "日期"])
        let ends = role(["end", "结束", "结束时间"])
        let zones = role(["timezone", "time_zone", "time zone", "时区"])
        let units = role(["unit", "units", "单位"])
        guard series.count <= 1, labels.count <= 1, units.count <= 1 else { return nil }

        func constant(_ index: Int) -> String? {
            guard let first = rows.first?[index], !first.isEmpty,
                  rows.allSatisfy({ $0[index] == first }) else { return nil }
            return first
        }
        var zone: String?
        if schedule {
            guard starts.count == 1, ends.count <= 1, zones.count <= 1,
                  heat ? ends.isEmpty : labels.count == 1,
                  kind != .gantt || ends.count == 1 else { return nil }
            if let index = zones.first { zone = constant(index) } else { zone = "UTC" }
            guard let zone, fields["timeZone"] == nil || fields["timeZone"] == .string(zone) else { return nil }
        } else if fields["timeZone"] != nil { return nil }

        var x: Int?, y: Int?, unit: String?
        if !schedule || heat {
            if let i = units.first {
                guard let value = constant(i) else { return nil }
                unit = value
            }
            if let proposed = fields["unit"], proposed.stringValue == nil || proposed.stringValue != unit { return nil }
            let reserved = Set(series + labels + (schedule ? starts + ends + zones : []) + units)
            func axis(_ key: String, aliases: Set<String>, inferSingle: Bool = false) -> Int? {
                if let selector = fields[key] {
                    guard let name = selector.stringValue, let i = columns.firstIndex(of: name),
                          !reserved.contains(i) else { return nil }
                    return i
                }
                let matches = role(aliases)
                if !matches.isEmpty { return matches.count == 1 ? matches.first : nil }
                guard inferSingle else { return nil }
                let candidates = columns.indices.filter { !reserved.contains($0) }
                guard candidates.count == 1, let i = candidates.first,
                      !["id", "index", "编号", "序号", "x", "横坐标"].contains(names[i]) else { return nil }
                return i
            }
            if kind == .scatter {
                guard let i = axis("xLabel", aliases: ["x", "横坐标"]) else { return nil }
                x = i
            }
            guard let i = axis("yLabel", aliases: ["y", "value", "数值", "值", "纵坐标"],
                               inferSingle: kind != .scatter), x != i else { return nil }
            y = i
        } else if fields["unit"] != nil { return nil }

        if schedule { x = starts.first }
        let yAxis = y ?? labels.first
        guard let yAxis, fields["xLabel"] == nil || fields["xLabel"] == x.map({ .string(columns[$0]) }),
              fields["yLabel"] == nil || fields["yLabel"] == .string(columns[yAxis]) else { return nil }
        var points = [ChatChart.Point]()
        for row in rows {
            var dx: Double?, dy: Double?
            if !schedule, let x {
                guard let n = Self.number(row[x]) else { return nil }
                dx = n
            }
            if let y {
                guard let n = Self.number(row[y]) else { return nil }
                dy = n
            }
            let end = schedule ? ends.first.map { row[$0] } : nil
            points.append(.init(label: labels.first.map { row[$0] }, series: series.first.map { row[$0] },
                                start: schedule ? starts.first.map { row[$0] } : nil,
                                end: kind == .timeline && end == "" ? nil : end, x: dx, y: dy))
        }
        let title = columns[yAxis] + (x.map { " · " + columns[$0] } ?? "")
        // Shared validator checks IANA identifiers, calendar dates, explicit
        // offsets, interval order, series count and field sizes before staging.
        guard let chart = try? ChatChart(kind: kind, title: title, unit: unit, timeZone: zone,
                                         xLabel: x.map { columns[$0] }, yLabel: columns[yAxis], points: points)
        else { return nil }
        return try? CJ.encoding(chart)
    }

    /// Labels and coordinates must have explicit roles in the document. Never
    /// infer axes from numeric ranges, send names to a geocoder, or sort stops.
    private func geography(_ kind: String, fields: [String: CJ]) -> CJ? {
        func matches(_ aliases: Set<String>) -> [Int] {
            columns.indices.filter { aliases.contains(columns[$0].lowercased()) }
        }
        func coordinate(_ text: String, limit: Double) -> Double? {
            guard let n = Self.number(text), abs(n) <= limit else { return nil }
            return n
        }
        let names = matches(["label", "name", "place", "stop", "location", "标签", "名称", "地点", "地点名称", "站点"])
        let latitudes = matches(["latitude", "lat", "纬度"])
        let longitudes = matches(["longitude", "lon", "lng", "经度"])
        let groups = matches(["series", "route", "系列", "路线"])
        guard names.count == 1, latitudes.count == 1, longitudes.count == 1, groups.count <= 1,
              let name = names.first, let lat = latitudes.first, let lon = longitudes.first,
              fields["unit"] == nil, fields["timeZone"] == nil,
              fields["xLabel"] == nil || fields["xLabel"] == .string(columns[lon]),
              fields["yLabel"] == nil || fields["yLabel"] == .string(columns[lat]) else { return nil }

        var points = [CJ]()
        var counts = [String: Int]()
        for row in rows {
            let label = row[name]
            guard !label.trimmingCharacters(in: .whitespaces).isEmpty, label.utf8.count <= 256,
                  let latitude = coordinate(row[lat], limit: 90),
                  let longitude = coordinate(row[lon], limit: 180) else { return nil }
            var point: [String: CJ] = ["label": .string(label), "latitude": .number(latitude),
                                     "longitude": .number(longitude)]
            if let column = groups.first {
                let series = row[column]
                guard !series.trimmingCharacters(in: .whitespaces).isEmpty, series.utf8.count <= 80 else { return nil }
                point["series"] = .string(series)
                counts[series, default: 0] += 1
                guard counts.count <= ChatChart.maxSeries else { return nil }
            }
            points.append(.object(point))
        }
        // An incomplete series cannot describe a route. Do not join separate
        // series together or drop an invalid stop to fill the gap.
        guard kind != "route" || (points.count >= 2 && counts.values.allSatisfy({ $0 >= 2 })) else { return nil }
        return .object(["kind": .string(kind), "title": .string(columns[name] + " · " + columns[lat] + " / " + columns[lon]),
                        "sample": .bool(false), "points": .array(points)])
    }
}
