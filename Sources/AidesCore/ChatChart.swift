import Foundation

/// A native, read-only chart. Neither permissions nor expressions are part of
/// the wire format. Only the host can resolve a source or sample a function.
public struct ChatChart: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case line, area, bar, horizontalBar, stackedBar, pie, donut, histogram, boxPlot, scatter
        case timeline, gantt, calendarHeatmap, map, route, function, parametric
    }

    public struct Point: Codable, Equatable, Sendable {
        public let label, series, start, end: String?
        public let x, y, latitude, longitude: Double?
        public let move: Bool?
        public let startDate, endDate: Date?

        private enum CodingKeys: String, CodingKey {
            case label, series, start, end, x, y, latitude, longitude, move
        }

        public init(label: String? = nil, series: String? = nil, start: String? = nil, end: String? = nil,
                    x: Double? = nil, y: Double? = nil, latitude: Double? = nil, longitude: Double? = nil,
                    move: Bool? = nil) {
            self.label = label
            self.series = series
            self.start = start
            self.end = end
            self.x = x
            self.y = y
            self.latitude = latitude
            self.longitude = longitude
            self.move = move
            self.startDate = start.flatMap(Self.instant)
            self.endDate = end.flatMap(Self.instant)
        }

        public init(from decoder: Decoder) throws {
            try self.init(ComponentJSON(from: decoder))
        }

        fileprivate init(_ raw: ComponentJSON) throws {
            guard let object = raw.objectValue, object.keys.allSatisfy({ CodingKeys(stringValue: $0) != nil })
            else { throw PlotPresentation.invalid }
            try self.init(label: raw.chartField("label", \.stringValue), series: raw.chartField("series", \.stringValue),
                          start: raw.chartField("start", \.stringValue), end: raw.chartField("end", \.stringValue),
                          x: raw.chartField("x", PlotPresentation.number), y: raw.chartField("y", PlotPresentation.number),
                          latitude: raw.chartField("latitude", PlotPresentation.number),
                          longitude: raw.chartField("longitude", PlotPresentation.number),
                          move: raw.chartField("move", \.boolValue))
        }

        fileprivate func valid(for kind: Kind) -> Bool {
            if let label, !PlotPresentation.validLabel(label, maxBytes: 256) { return false }
            if let series, !PlotPresentation.validLabel(series) { return false }
            for case let number? in [x, y, latitude, longitude] {
                guard PlotPresentation.number(.number(number)) != nil else { return false }
            }
            if kind != .function && kind != .parametric && move != nil { return false }
            if kind != .map && kind != .route && (latitude != nil || longitude != nil) { return false }
            if kind != .timeline && kind != .gantt && kind != .calendarHeatmap && (start != nil || end != nil) {
                return false
            }
            switch kind {
            case .line, .area:
                // Absence of y marks a gap, never a zero.
                return label != nil || x != nil
            case .pie, .donut:
                // Leave negative or all-zero totals to the native fallback.
                return label != nil && x == nil && y != nil && series == nil
            case .bar, .horizontalBar, .stackedBar:
                return label != nil && x == nil && y != nil
            case .histogram, .boxPlot:
                return x == nil && y != nil
            case .scatter, .function, .parametric:
                return x != nil && y != nil
            case .timeline, .gantt:
                guard label != nil, let startDate, x == nil, y == nil else { return false }
                if end == nil { return kind == .timeline }
                guard let endDate else { return false }
                return endDate >= startDate
            case .calendarHeatmap:
                return startDate != nil && end == nil && x == nil && y != nil
            case .map, .route:
                guard let latitude, let longitude, label != nil, x == nil, y == nil else { return false }
                return (-90...90).contains(latitude) && (-180...180).contains(longitude)
            }
        }

        // Compile once for large schedules. NSRegularExpression is immutable
        // and can be used from multiple host and desktop tasks.
        private static let timestamp = try! NSRegularExpression(
            pattern: #"\A([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2})(?::([0-9]{2})(?:\.([0-9]{1,9}))?)?(?:Z|([+-])([0-9]{2}):?([0-9]{2}))\z"#
        )

        // Require an explicit offset. Check civil dates before Calendar can
        // normalize them. Preserve the source strings for audit and CSV export.
        private static func instant(_ raw: String) -> Date? {
            guard raw.utf8.count <= 35,
                  let match = timestamp.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) else { return nil }
            func part(_ index: Int) -> Substring? {
                Range(match.range(at: index), in: raw).map { raw[$0] }
            }
            func number(_ index: Int) -> Int {
                part(index).flatMap { Int($0) } ?? 0
            }
            let year = number(1), month = number(2), day = number(3)
            let hour = number(4), minute = number(5), second = number(6)
            let offsetHour = number(9), offsetMinute = number(10)
            let offset = offsetHour * 60 + offsetMinute
            guard year > 0, offsetMinute < 60, offset <= 14 * 60,
                  let zone = TimeZone(secondsFromGMT: offset * (part(8) == "-" ? -60 : 60)) else { return nil }
            let date = DateComponents(calendar: Calendar(identifier: .iso8601), timeZone: zone, year: year,
                                      month: month, day: day, hour: hour, minute: minute, second: second)
            guard date.isValidDate, let instant = date.date else { return nil }
            return instant.addingTimeInterval(part(7).flatMap { Double("0." + $0) } ?? 0)
        }
    }

    public static let maxPoints = min(4_096, MessagePresentationLimits.maxChartPoints)
    public static let maxSeries = 8
    public let kind: Kind
    public let title: String
    public let unit, timeZone, xLabel, yLabel: String?
    public let sample: Bool
    public let points: [Point]

    public init(kind: Kind, title: String, unit: String? = nil, timeZone: String? = nil,
                xLabel: String? = nil, yLabel: String? = nil, sample: Bool = false, points: [Point]) throws {
        guard (1...Self.maxPoints).contains(points.count),
              PlotPresentation.validLabel(title, maxBytes: 256),
              [unit, xLabel, yLabel].compactMap({ $0 }).allSatisfy({ PlotPresentation.validLabel($0) })
        else { throw PlotPresentation.invalid }
        if let timeZone, !Self.zones.contains(timeZone) { throw PlotPresentation.invalid }
        var series = Set<String?>()
        for point in points {
            series.insert(point.series)
            guard series.count <= Self.maxSeries, point.valid(for: kind) else { throw PlotPresentation.invalid }
        }
        self.kind = kind
        self.title = title
        self.unit = unit
        self.timeZone = timeZone
        self.xLabel = xLabel
        self.yLabel = yLabel
        self.sample = sample
        self.points = points
    }

    private static let zones = Set(TimeZone.knownTimeZoneIdentifiers).union(["UTC", "Etc/UTC", "GMT", "Etc/GMT"])

    public init(from decoder: Decoder) throws {
        try self.init(ComponentJSON(from: decoder))
    }

    public init(_ payload: ComponentJSON) throws {
        guard var fields = payload.objectValue, let rows = fields.removeValue(forKey: "points")?.arrayValue,
              (1...Self.maxPoints).contains(rows.count) else { throw PlotPresentation.invalid }
        try self.init(metadata: .object(fields), points: rows.map(Point.init))
    }

    /// Server-generated samples use the same metadata validation without a
    /// second JSON round trip. A supplied points field cannot override them.
    package init(metadata payload: ComponentJSON, points: [Point]) throws {
        guard let object = payload.objectValue, object["points"] == nil,
              object.keys.allSatisfy({ CodingKeys(stringValue: $0) != nil }),
              let name = payload["kind"]?.stringValue, let kind = Kind(rawValue: name),
              let title = payload["title"]?.stringValue else { throw PlotPresentation.invalid }
        try self.init(kind: kind, title: title, unit: payload.chartField("unit", \.stringValue),
                      timeZone: payload.chartField("timeZone", \.stringValue),
                      xLabel: payload.chartField("xLabel", \.stringValue), yLabel: payload.chartField("yLabel", \.stringValue),
                      sample: payload.chartField("sample", \.boolValue) ?? false, points: points)
    }

    /// Use at byte boundaries to catch repeated (including escaped) members
    /// before JSONDecoder can collapse them.
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= ArtifactFormat.chart.maximumBytes else { throw PlotPresentation.invalid }
        return try Self(ComponentJSONDocument.decode(data, path: "chart", maxDepth: 3))
    }
}

private extension ComponentJSON {
    func chartField<T>(_ key: String, _ field: (ComponentJSON) -> T?) throws -> T? {
        guard let raw = self[key] else { return nil }
        guard let result = field(raw) else { throw PlotPresentation.invalid }
        return result
    }
}
