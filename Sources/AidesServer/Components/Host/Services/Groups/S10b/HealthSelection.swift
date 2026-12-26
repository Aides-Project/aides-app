import AidesCore
import Foundation

/// A metric is both a scope and a separately selectable local resource. A
/// wider OAuth token never implies consent for another operation or purpose.
struct HealthSelection: Sendable {
    enum Metric: String, CaseIterable {
        case sleep, activity, weight

        var operation: String {
            switch self {
            case .sleep: "googlesleep"
            case .activity: "exercise"
            case .weight: "weight"
            }
        }

        var dataType: String { self == .activity ? "exercise" : rawValue }

        var timeField: String {
            switch self {
            case .sleep: "sleep.interval.civil_end_time"
            case .activity: "exercise.interval.civil_start_time"
            case .weight: "weight.sample_time.civil_time"
            }
        }
    }

    static let origin = "https://health.googleapis.com"
    static let routes = Metric.allCases.map { metric in
        ServiceRoute(profile: "googlehealth", operation: metric.operation, action: "read", origin: origin,
                     endpoint: .official(origin), methods: ["oauth"], scopes: [metric.rawValue], callers: ["view"],
                     inputs: metric == .weight ? ["resource","from","to","unit","origin"] : ["resource","from","to"],
                     uses: [.display])
    }

    let metric: Metric
    let healthUser: String
    let from: String
    let to: String
    let unit: String
    let weightOrigin: String

    init(operation: String, input: CJ, caller: String, selector: String?, settings: CJ,
         subject: String, scopes: Set<String>, grant: DataPurposeGrant?) throws {
        guard let metric = Metric.allCases.first(where: { $0.operation == operation }),
              let route = Self.routes.first(where: { $0.operation == operation }),
              route.callers.contains(caller), grant?.allowed == [.display],
              let match = subject.wholeMatch(of: /[a-zA-Z0-9_-]{1,255}:([a-zA-Z0-9_-]{1,255})/),
              scopes.isSubset(of: Set(Metric.allCases.map(\.rawValue))), scopes.contains(metric.rawValue),
              selector == metric.rawValue, input["resource"] == .string(metric.rawValue),
              settings["resources"]?.strings.contains(metric.rawValue) == true,
              settings["resourcePurposes"] == nil ||
              settings["resourcePurposes"]?[metric.rawValue]?.strings.contains("display") == true
        else { throw ComponentAdapterError.denied }
        try route.requirePurposes(grant)
        let unit = input["unit"]?.stringValue ?? "kg"
        let origin = input["origin"]?.stringValue ?? "both"
        guard let fields = input.objectValue, route.inputs.isSuperset(of: fields.keys),
              fields.values.allSatisfy({ $0.stringValue != nil }),
              ["kg","lb"].contains(unit), ["manual","scale","both"].contains(origin),
              let from = input["from"]?.stringValue, let to = input["to"]?.stringValue,
              let start = Self.day(from), let end = Self.day(to),
              (1...90).contains(end.timeIntervalSince(start) / 86_400)
        else { throw ComponentAdapterError.invalid }
        self.metric = metric
        healthUser = String(match.1)
        self.from = from
        self.to = to
        self.unit = unit
        weightOrigin = origin
    }

    static func day(_ value: String) -> Date? {
        guard value.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
              let date = try? Date(value + "T00:00:00Z", strategy: .iso8601),
              date.ISO8601Format().prefix(10) == value else { return nil }
        return date
    }

    var path: [String] {
        ["v4","users","me","dataTypes",metric.dataType,metric == .weight ? "dataPoints" : "dataPoints:reconcile"]
    }

    func query(cursor: String? = nil) -> [URLQueryItem] {
        let field = metric.timeField
        var query = [
            URLQueryItem(name: "filter", value: "\(field) >= \"\(from)\" AND \(field) < \"\(to)\""),
            URLQueryItem(name: "pageSize", value: "25")
        ]
        if metric != .weight {
            query.append(.init(name: "dataSourceFamily", value: "users/me/dataSourceFamilies/google-wearables"))
        }
        if let cursor { query.append(.init(name: "pageToken", value: cursor)) }
        return query
    }
}
