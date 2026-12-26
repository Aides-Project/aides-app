import AidesCore
import Foundation

/// Google returns UTC timestamps and a separate offset for each observation.
/// Preserve wall-clock grouping, but always measure elapsed time in UTC.
struct HealthInstant {
    let utc: Date
    let local: String
    var day: String { String(local.prefix(10)) }

    static func parse(_ raw: String) throws -> Date {
        guard raw.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,9})?Z/) != nil,
              HealthSelection.day(String(raw.prefix(10))) != nil,
              let date = try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: raw.contains(".")))
        else { throw ComponentAdapterError.invalid }
        return date
    }

    init(_ value: CJ, time: String, offset: String) throws {
        guard let text = value[time]?.stringValue,
              let zone = value[offset]?.stringValue, zone.wholeMatch(of: /-?[0-9]{1,5}s/) != nil,
              let seconds = Int(zone.dropLast()), abs(seconds) <= 14 * 3600, seconds % 60 == 0
        else { throw ComponentAdapterError.invalid }
        utc = try Self.parse(text)
        let display = utc.addingTimeInterval(Double(seconds)).ISO8601Format()
        let sign = seconds < 0 ? "-" : "+"
        let suffix = String(format: "%02d:%02d", abs(seconds) / 3600, abs(seconds) % 3600 / 60)
        let fraction = String(text.dropFirst(19).dropLast())
        local = String(display.dropLast()) + fraction + sign + suffix
    }
}

struct HealthPoint {
    let id: String
    let instant: Date
    let revision: Date?
    let item: CJ

    init?(_ raw: CJ, selection: HealthSelection) throws {
        let kind = selection.metric.dataType
        guard let name = (raw["dataPointName"] ?? raw["name"])?.stringValue,
              raw["name"] == nil || raw["name"] == .string(name),
              let data = raw[kind], data.objectValue != nil
        else { throw ComponentAdapterError.invalid }
        let parts = name.components(separatedBy: "/")
        guard parts.count == 6, parts[0] == "users", ["me",selection.healthUser].contains(parts[1]),
              parts[2] == "dataTypes", parts[3] == kind, parts[4] == "dataPoints",
              parts[5].wholeMatch(of: /[a-zA-Z0-9_-]{1,128}/) != nil else { throw ComponentAdapterError.denied }
        id = parts[5]
        var row: [String:CJ] = ["id":.string(id)]
        let source = raw["dataSource"]
        let date: String
        switch selection.metric {
        case .weight:
            guard let source, let device = Self.weightDevice(source),
                  selection.weightOrigin == "both" || selection.weightOrigin == device else { return nil }
            guard let sample = data["sampleTime"], case .number(let grams) = data["weightGrams"],
                  (0...1_000_000).contains(grams) else { throw ComponentAdapterError.invalid }
            let observed = try HealthInstant(sample, time: "physicalTime", offset: "utcOffset")
            instant = observed.utc
            date = observed.day
            row["device"] = .string(device)
            row["unit"] = .string(selection.unit)
            row["value"] = .number(grams / (selection.unit == "kg" ? 1000 : 453.59237))
            row["time"] = .string(observed.local)
        case .sleep, .activity:
            guard let device = Self.wearable(source),
                  data["metadata"]?["manuallyEdited"] != .bool(true) else { return nil }
            guard let interval = data["interval"] else { throw ComponentAdapterError.invalid }
            let start = try HealthInstant(interval, time: "startTime", offset: "startUtcOffset")
            let end = try HealthInstant(interval, time: "endTime", offset: "endUtcOffset")
            let duration = end.utc.timeIntervalSince(start.utc)
            guard duration > 0, duration <= 90 * 86_400 else { throw ComponentAdapterError.invalid }
            instant = start.utc
            row["device"] = .string(device)
            row["start"] = .string(start.local)
            row["end"] = .string(end.local)
            if selection.metric == .sleep {
                date = end.day
                row["spanSeconds"] = .int(Int(duration.rounded()))
                if let seconds = Self.asleep(data, start: start.utc, end: end.utc) {
                    row["asleepSeconds"] = .int(seconds)
                }
            } else {
                date = start.day
                row["durationMillis"] = .int(Int((duration * 1000).rounded()))
                if let sport = data["exerciseType"]?.stringValue,
                   sport.wholeMatch(of: /[A-Z][A-Z0-9_]{0,95}/) != nil {
                    row["sport"] = .string(sport)
                }
            }
        }
        guard selection.from <= date, date < selection.to else { throw ComponentAdapterError.invalid }
        row["date"] = .string(date)
        if let modified = data["updateTime"]?.stringValue {
            revision = try HealthInstant.parse(modified)
            row["modified"] = .string(modified)
        } else { revision = nil }
        item = .object(row)
    }

    private static func weightDevice(_ source: CJ) -> String? {
        let form = source["device"]?["formFactor"]?.stringValue
        switch source["recordingMethod"]?.stringValue {
        case "MANUAL": return "manual"
        case "ACTIVELY_MEASURED","PASSIVELY_MEASURED": return form == "SCALE" ? "scale" : nil
        case nil,"RECORDING_METHOD_UNSPECIFIED": return form == "SCALE" ? "scale" : nil
        default: return nil
        }
    }

    /// Reconcile v4 can omit per-device metadata. Only the pinned wearable
    /// family is then known. Neither FITBIT as uploader nor a free-form name
    /// alone proves a specific device.
    private static func wearable(_ source: CJ?) -> String? {
        guard let source else { return "Google wearable" }
        guard source.objectValue != nil, source["recordingMethod"] != .string("MANUAL"),
              source["platform"] == nil || source["platform"] == .string("FITBIT") else { return nil }
        let device = source["device"]
        if let form = device?["formFactor"]?.stringValue,
           !["WATCH","FITNESS_BAND","FORM_FACTOR_UNSPECIFIED"].contains(form) { return nil }
        if device?["manufacturer"] == .string("Fitbit") { return "Fitbit" }
        if device?["manufacturer"] == .string("Google"), device?["formFactor"] == .string("WATCH"),
           let name = device?["displayName"]?.stringValue,
           name.wholeMatch(of: /(?:Google )?Pixel Watch(?: [0-9]+)?/) != nil { return "Pixel Watch" }
        return "Google wearable"
    }

    private static func asleep(_ data: CJ, start: Date, end: Date) -> Int? {
        if let minutes = data["summary"]?["minutesAsleep"]?.stringValue.flatMap(Int.init),
           minutes >= 0, minutes <= Int(end.timeIntervalSince(start)) / 60 { return minutes * 60 }
        // Short awakenings overlap stages. Without Google's summary do not
        // infer sleep across an interruption, a hole or an unknown stage.
        guard let stages = data["stages"]?.arrayValue, stages.count <= 4096,
              data["shortAwakenings"]?.list.isEmpty != false,
              data["outOfBedSegments"]?.list.isEmpty != false else { return nil }
        var cursor = start
        var seconds: Double = 0
        for stage in stages {
            guard let a = stage["startTime"]?.stringValue, let b = stage["endTime"]?.stringValue,
                  let first = try? HealthInstant.parse(a), let last = try? HealthInstant.parse(b),
                  first == cursor, first < last, last <= end else { return nil }
            switch stage["type"]?.stringValue {
            case "LIGHT","DEEP","REM","ASLEEP": seconds += last.timeIntervalSince(first)
            case "AWAKE","RESTLESS": break
            default: return nil
            }
            cursor = last
        }
        return cursor == end ? Int(seconds.rounded()) : nil
    }

    func insert(into points: inout [String:HealthPoint]) throws {
        if let previous = points[id] {
            if previous.item == item { return }
            guard let old = previous.revision, let revision, old != revision else { throw ComponentAdapterError.conflict }
            if old > revision { return }
        }
        points[id] = self
    }
}
