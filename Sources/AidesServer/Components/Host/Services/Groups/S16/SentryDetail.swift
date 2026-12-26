import AidesCore
import Foundation

extension SentryRead {
    /// Issue and event detail endpoints do not take a project filter. First
    /// reproduce membership in the approved project, environment and period.
    func detail() async throws -> CJ {
        guard let id = scope.issue else { throw ComponentAdapterError.invalid }
        let page = try await scan()
        guard let issue = page.issues.first(where: { $0.id == id }) else {
            return result(page.partial ? "partial" : "unavailable")
        }
        let (record, _) = try await get(base + [id], [environment])
        try SentryIssue.validate(record, scope: scope)
        guard record["id"] == .string(id) else { throw ComponentAdapterError.denied }
        let first = try release(record["firstRelease"])
        guard scope.version == nil || first == scope.version else { throw ComponentAdapterError.denied }
        var fields = issue.fields
        fields["firstRelease"] = first.map(CJ.string)
        fields["association"] = .string("none")
        var frames = [CJ]()
        var status = "ok"
        do {
            let (event, _) = try await get(base + [id, "events", "latest"], window())
            let date = try SentryIssue.instant(event["dateCreated"])
            guard event["groupID"] == .string(id), matchesProject(event["projectID"]),
                  matchesProject(event["project"]?["id"]),
                  let eventID = event["eventID"]?.stringValue,
                  eventID.wholeMatch(of: /[0-9a-f]{32}/) != nil, date >= start, date < now,
                  event["environment"].map({ $0 == .string(scope.environment) }) ?? true,
                  try tag("environment", in: event) == scope.environment
            else { throw ComponentAdapterError.denied }
            let value = try release(event["release"])
            let tagged = try tag("release", in: event)
            guard event["release"] == nil || event["release"] == .null || tagged == nil || value == tagged
            else { throw ComponentAdapterError.denied }
            let version = value ?? SentryScope.release(tagged)
            fields["eventDate"] = .string(date.ISO8601Format())
            fields["release"] = version.map(CJ.string)
            fields.merge(scope.association(release: version)) { _, new in new }
            frames = try Self.frames(event)
        } catch let failure as SentryFailure where failure.status == "unavailable" {
            // An expired event need not hide the verified issue. Authorization
            // failures, malformed replies and permission changes still abort.
            status = "partial"
        }
        fields["frames"] = .array(frames)
        return result(status, items: [.object(fields)], fields: ["frames": .array(frames)])
    }

    private func matchesProject(_ value: CJ?) -> Bool {
        guard let value else { return true }
        if let number = value.intValue, number <= 9_007_199_254_740_991 { return String(number) == scope.project }
        return value == .string(scope.project)
    }

    private func release(_ field: CJ?) throws -> String? {
        guard let field, field != .null else { return nil }
        if let projects = field["projects"] {
            guard let list = projects.arrayValue, list.count <= 500,
                  list.contains(where: { $0["id"] != nil && matchesProject($0["id"]) })
            else { throw ComponentAdapterError.denied }
        }
        return SentryScope.release(field["version"]?.stringValue ?? field.stringValue)
    }

    private func tag(_ key: String, in event: CJ) throws -> String? {
        guard let list = event["tags"]?.arrayValue, list.count <= 512 else { throw ComponentAdapterError.invalid }
        let matching = list.filter { $0["key"] == .string(key) }
        guard let first = matching.first else { return nil }
        guard matching.count == 1, let value = first["value"]?.stringValue else { throw ComponentAdapterError.invalid }
        return value
    }

    /// Only include frame positions and the in-app flag. Filenames, function
    /// names, local variables, request fields and breadcrumbs are untrusted.
    static func frames(_ event: CJ) throws -> [CJ] {
        guard let entries = event["entries"]?.arrayValue, entries.count <= 128 else { throw ComponentAdapterError.invalid }
        var output = [CJ]()
        for entry in entries.reversed() where entry["type"] == .string("exception") {
            guard let exceptions = entry["data"]?["values"]?.arrayValue, exceptions.count <= 128
            else { throw ComponentAdapterError.invalid }
            for exception in exceptions.reversed() {
                guard let stack = exception["stacktrace"], stack != .null else { continue }
                guard let frames = stack["frames"]?.arrayValue, frames.count <= 4096
                else { throw ComponentAdapterError.invalid }
                for row in frames.reversed() {
                    var frame = [String:CJ]()
                    if let line = row["lineNo"]?.intValue, (1...100000000).contains(line) { frame["line"] = .int(line) }
                    if let col = row["colNo"]?.intValue, (0...100000000).contains(col) { frame["column"] = .int(col) }
                    if case .bool(let app) = row["inApp"] { frame["inApp"] = .bool(app) }
                    guard !frame.isEmpty else { continue }
                    frame["index"] = .int(output.count + 1)
                    output.append(.object(frame))
                    if output.count == 12 { return output }
                }
            }
        }
        return output
    }
}
