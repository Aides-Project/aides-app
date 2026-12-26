import AidesCore
import Foundation

/// A date is a source-local label. UTC is used only to count civil days,
/// never to reinterpret a sleep or exercise timestamp.
struct HealthWindow: Sendable {
    let dates: [String]
    let days: Int
    let compare: Bool
    var start: String { dates[days] }
    var end: String { dates[2 * days] }

    init?(days: Int, through: String, compare: Bool = true) {
        guard (1...90).contains(days), let last = PolarTime.day(through) else { return nil }
        let labels = (1 - days * 2...1).map {
            String(last.addingTimeInterval(Double($0 * 86_400)).ISO8601Format().prefix(10))
        }
        guard let first = labels.first, let end = labels.last,
              PolarTime.day(first) != nil, PolarTime.day(end) != nil, end > through,
              zip(labels, labels.dropFirst()).allSatisfy({ $0.0 < $0.1 }) else { return nil }
        self.days = days
        self.compare = compare
        dates = labels
    }

    /// Stay within each provider's limit. Request the current period first
    /// when two reads are necessary, and never continue after a backoff.
    var ranges: [Range<String>] {
        if !compare { return [start..<end] }
        return days <= 45 ? [dates[0]..<end] : [start..<end, dates[0]..<start]
    }
}

struct HealthReviewQuery: Sendable {
    enum Metric: String, Sendable { case sleep, activity, weight }
    enum Provider: String, Sendable {
        case polar, googlehealth
        var attribution: String { self == .polar ? "Polar" : "Google Health" }
    }
    struct Choice: Sendable {
        let provider: Provider
        let binding: UUID
        let version: Int
        let connector: UUID
        let connectorVersion: Int
        let connection: UUID
        let resource: String
        let operation: String
    }
    let workspace: UUID
    let area: UUID
    let installation: String
    let generation: UUID
    let revision: Int
    let metric: Metric
    let window: HealthWindow
    let choices: [Choice]
    let presentations: Set<Int>
    let unit: String
    let origin: String
    let heartRate: Bool
    let widget: CJ?

    init?(_ body: CJ) {
        let allowed: Set<String> = ["action", "workspaceID", "area", "installation", "generation", "revision",
                                    "hostCapabilities", "presentationVersions", "days", "through", "metric",
                                    "sources", "widget", "compare", "unit", "origin", "heartRate"]
        guard let keys = body.objectValue?.keys, Set(keys).isSubset(of: allowed),
              body["action"] == .string("healthReview"), let workspace = body["workspaceID"]?.uuid,
              let area = body["area"]?.uuid, let installation = body["installation"]?.uuid,
              let generation = body["generation"]?.uuid, let revision = body["revision"]?.intValue, revision >= 0,
              let versions = body["presentationVersions"]?.arrayValue, (1...16).contains(versions.count),
              versions.allSatisfy({ ($0.intValue ?? 0) > 0 }),
              let days = body["days"]?.intValue, let end = body["through"]?.stringValue,
              let compare = (body["compare"] ?? .bool(true)).boolValue,
              let window = HealthWindow(days: days, through: end, compare: compare),
              let metric = Metric(rawValue: body["metric"]?.text ?? ""),
              let sources = body["sources"]?.arrayValue, (1...2).contains(sources.count)
        else { return nil }
        var choices = [Choice]()
        for row in sources {
            guard row.objectValue?.count == 6, let provider = Provider(rawValue: row["provider"]?.text ?? ""),
                  let page = row["binding"]?.uuid, let version = row["version"]?.intValue, version >= 0,
                  let connector = row["connector"]?.uuid, let cv = row["connectorVersion"]?.intValue, cv >= 0,
                  let connection = row["connection"]?.uuid,
                  !choices.contains(where: { $0.provider == provider || $0.binding == page ||
                      $0.connector == connector || $0.connection == connection }) else { return nil }
            let resource: String
            let operation: String
            switch (provider, metric) {
            case (.polar, .sleep): resource = "sleep"; operation = "sleep"
            case (.polar, .activity): resource = "training"; operation = "training"
            case (.polar, .weight): return nil
            case (.googlehealth, .sleep): resource = "sleep"; operation = "googlesleep"
            case (.googlehealth, .activity): resource = "activity"; operation = "exercise"
            case (.googlehealth, .weight): resource = "weight"; operation = "weight"
            }
            choices.append(Choice(provider: provider, binding: page, version: version, connector: connector,
                                  connectorVersion: cv, connection: connection, resource: resource, operation: operation))
        }
        widget = body["widget"]
        if let widget {
            guard widget.objectValue?.count == 3, (widget["widgetRevision"]?.intValue ?? -1) >= 0,
                  widget["binding"]?.uuid != nil,
                  (widget["version"]?.intValue ?? -1) >= 0, days == 7, !compare, choices.count == 1,
                  body["heartRate"] == nil, body["unit"] == nil, body["origin"] == nil else { return nil }
        }
        let unit = (body["unit"] ?? .string("kg")).text
        let origin = (body["origin"] ?? .string("both")).text
        guard metric == .weight || (body["unit"] == nil && body["origin"] == nil),
              ["kg", "lb"].contains(unit), ["scale", "manual", "both"].contains(origin),
              body["heartRate"] == nil || (body["heartRate"]?.boolValue != nil &&
                choices.contains(where: { $0.operation == "training" })) else { return nil }
        self.workspace = workspace
        self.area = area
        self.installation = installation.uuidString
        self.generation = generation
        self.revision = revision
        self.window = window
        self.metric = metric
        self.choices = choices
        self.unit = unit
        self.origin = origin
        self.heartRate = body["heartRate"] == .bool(true)
        self.presentations = Set(versions.compactMap(\.intValue))
    }

    func input(_ choice: Choice, range: Range<String>) -> CJ {
        var input: [String: CJ] = ["resource": .string(choice.resource), "from": .string(range.lowerBound),
                                  "to": .string(range.upperBound)]
        if choice.operation == "training" && heartRate { input["heartRate"] = .string("yes") }
        if choice.operation == "weight" {
            input["unit"] = .string(unit)
            input["origin"] = .string(origin)
        }
        return .object(input)
    }
}
