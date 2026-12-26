import AidesCore
import Foundation

/// A paired client can select only existing pages and their resources. It
/// cannot describe a request, a result mapping, an account or another caller.
struct AnalyticsQuery: Sendable {
    typealias Source = AnalyticsWindow.Source
    struct Selection: Sendable {
        let page: UUID
        let version: Int
        let resource: String
    }
    let installation: String
    let generation: UUID
    let workspace: UUID
    let area: UUID
    let project: UUID?
    let window: AnalyticsWindow
    let presentations: Set<Int>
    let selections: [Source: Selection]

    init?(_ body: ComponentJSON) {
        let allowed: Set<String> = ["action", "workspaceID", "area", "project", "installation", "generation",
                                    "hostCapabilities", "presentationVersions", "days", "endDate", "sources"]
        guard let fields = body.objectValue, Set(fields.keys).isSubset(of: allowed),
              body["action"] == .string("websiteComparison"),
              let workspace = UUID(uuidString: body["workspaceID"]?.stringValue ?? ""),
              let installation = UUID(uuidString: body["installation"]?.stringValue ?? ""),
              let generation = UUID(uuidString: body["generation"]?.stringValue ?? ""),
              let versions = body["presentationVersions"]?.arrayValue, (1...16).contains(versions.count),
              versions.allSatisfy({ ($0.intValue ?? -1) > 0 }),
              let area = UUID(uuidString: body["area"]?.stringValue ?? ""),
              let days = body["days"]?.intValue, let end = body["endDate"]?.stringValue,
              let window = AnalyticsWindow(days: days, end: end),
              let sources = body["sources"]?.objectValue, !sources.isEmpty else { return nil }
        let project = UUID(uuidString: body["project"]?.stringValue ?? "")
        guard body["project"] == nil || project != nil else { return nil }
        var selections = [Source: Selection]()
        for (name, row) in sources {
            guard let source = Source(rawValue: name), row.objectValue?.count == 3,
                  let page = UUID(uuidString: row["binding"]?.stringValue ?? ""),
                  !selections.values.contains(where: { $0.page == page }),
                  let version = row["version"]?.intValue, version >= 0,
                  let resource = row["resource"]?.stringValue, (1...512).contains(resource.utf8.count),
                  resource.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            selections[source] = Selection(page: page, version: version, resource: resource)
        }
        self.installation = installation.uuidString
        self.workspace = workspace
        self.generation = generation
        self.presentations = Set(versions.compactMap(\.intValue))
        self.area = area
        self.project = project
        self.window = window
        self.selections = selections
    }

    func input(for source: Source, resource: String) -> ComponentJSON {
        var fields: [String: ComponentJSON] = [
            "resource": .string(resource), "days": .number(Double(window.days)), "endDate": .string(window.currentEnd)
        ]
        if source == .ga4 { fields["traffic"] = .string("organic") }
        return .object(fields)
    }
}

/// This accumulator holds only the approved numeric projections. Unread and
/// revoked sources remain unavailable without carrying any identifying data.
struct AnalyticsSummary {
    private let query: AnalyticsQuery
    private var host: String?
    private var site: String?
    private(set) var columns: [String: ComponentJSON] = [:]

    init(query: AnalyticsQuery) {
        self.query = query
        for source in query.selections.keys { columns[source.rawValue] = .object(["status": .string("denied")]) }
    }

    mutating func accept(_ data: ComponentJSON, from source: AnalyticsQuery.Source,
                         connectorVersion: Int, packageVersion: String, snapshot: UUID) -> Bool {
        guard let selection = query.selections[source] else { return false }
        let key = source.rawValue
        if let reason = data["status"]?.stringValue,
           ["denied", "offline", "rateLimited", "unavailable"].contains(reason) {
            columns[key] = .object(["status": .string(reason)])
            return false
        }
        guard var column = query.window.project(data, source: source, resource: selection.resource)?.objectValue else {
            columns[key] = .object(["status": .string("invalid")])
            return false
        }
        column["binding"] = .string(selection.page.uuidString)
        column["pageVersion"] = .number(Double(selection.version))
        column["connectorVersion"] = .number(Double(connectorVersion))
        column["packageVersion"] = .string(packageVersion)
        // Never use this observation ID as an ETag or write precondition.
        column["snapshot"] = .string(snapshot.uuidString)
        columns[key] = .object(column)
        if source == .ga4 { host = data["host"]?.stringValue }
        if source == .searchconsole { site = data["site"]?.stringValue }
        return true
    }

    /// The combined grant already bounds connector and account lifetimes.
    /// Page grants are independent. Only columns carrying data constrain the
    /// report, so a denied sibling cannot hide an unrelated authorized result.
    func displayExpiry(grant: Date, settings: [UUID: ComponentJSON], now: Date = .now) -> Int? {
        var deadline = min(grant, now.addingTimeInterval(300))
        var included = false
        for (source, selection) in query.selections {
            guard let binding = columns[source.rawValue]?["binding"] else { continue }
            guard binding == .string(selection.page.uuidString),
                  let page = settings[selection.page]?.objectValue else { return nil }
            included = true
            if let field = page["expires"] {
                guard let seconds = field.intValue else { return nil }
                deadline = min(deadline, Date(timeIntervalSince1970: Double(seconds)))
            }
        }
        // The wire protocol transmits whole seconds. Do not issue a deadline
        // that has already elapsed by the time it is rounded down.
        let seconds = deadline.timeIntervalSince1970.rounded(.down)
        guard included, seconds > now.timeIntervalSince1970 else { return nil }
        return Int(exactly: seconds)
    }

    var domain: String { AnalyticsWindow.domainStatus(host: host, site: site) }

    var coverage: String {
        if domain == "mismatch" { return "mismatch" }
        if columns.values.contains(where: { $0["status"] != .string("ok") }) { return "partial" }
        return columns.count == 1 ? "single" : "ok"
    }
}
