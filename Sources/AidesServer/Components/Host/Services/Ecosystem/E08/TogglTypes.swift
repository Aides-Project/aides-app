import AidesCore
import Foundation

struct TogglScope: Sendable {
    let user: Int
    let workspace: Int
    let project: Int
    var selector: String { "\(workspace)-\(project)" }
    var root: [String] { ["workspaces", String(workspace)] }
    var account: String { "Toggl Track · \(user) · \(selector)" }

    static func id(_ raw: String) throws -> Int {
        guard let number = Int(raw), (1...9_007_199_254_740_991).contains(number),
              String(number) == raw else { throw ComponentAdapterError.invalid }
        return number
    }

    init(subject: String, selector: String) throws {
        let pair = selector.components(separatedBy: "-")
        guard pair.count == 2 else { throw ComponentAdapterError.invalid }
        user = try Self.id(subject)
        workspace = try Self.id(pair[0])
        project = pair[1] == "0" ? 0 : try Self.id(pair[1])
    }

    func contains(_ row: CJ) throws -> Bool {
        guard row["user_id"] == .int(user), let wid = row["workspace_id"]?.intValue, wid > 0,
              row["project_id"] == .null || (row["project_id"]?.intValue ?? 0) > 0
        else { throw ComponentAdapterError.denied }
        return wid == workspace && (row["project_id"]?.intValue ?? 0) == project
    }
}

enum TogglClock {
    static func parse(_ value: String, input: Bool = false) throws -> Date {
        guard value.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})/) != nil,
              !input || !value.contains(".") else { throw ComponentAdapterError.invalid }
        let iso = ISO8601DateFormatter()
        if value.contains(".") { iso.formatOptions.insert(.withFractionalSeconds) }
        guard let date = iso.date(from: value) else { throw ComponentAdapterError.invalid }
        if input {
            let offset = String(value.suffix(6))
            if !value.hasSuffix("Z") {
                guard let hour = Int(offset.dropFirst().prefix(2)), let minutes = Int(offset.suffix(2)),
                      minutes < 60, hour * 60 + minutes <= 840, offset != "-00:00"
                else { throw ComponentAdapterError.invalid }
                iso.timeZone = TimeZone(secondsFromGMT: (hour * 3600 + minutes * 60) * (offset.hasPrefix("-") ? -1 : 1))
            }
            guard iso.string(from: date).prefix(19) == value.prefix(19) else { throw ComponentAdapterError.invalid }
        }
        return date
    }
}

struct TogglEntry: Sendable, Equatable {
    let id: String
    let version: String
    let title: String
    let tags: [String]
    let start: Date
    let stop: Date?
    let seconds: Int

    init(_ row: CJ, in scope: TogglScope) throws {
        guard try scope.contains(row) else { throw ComponentAdapterError.denied }
        guard let key = row["id"]?.intValue, let at = row["at"]?.stringValue,
              let begun = row["start"]?.stringValue, let duration = row["duration"]?.intValue,
              row["description"] == .null || row["description"]?.stringValue != nil,
              row["tags"] == nil || row["tags"] == .null || row["tags"]?.arrayValue != nil
        else { throw ComponentAdapterError.invalid }
        id = String(try TogglScope.id(String(key)))
        version = at
        _ = try TogglClock.parse(at)
        title = row["description"]?.stringValue ?? ""
        tags = try (row["tags"]?.arrayValue ?? []).map {
            guard let tag = $0.stringValue, !tag.isEmpty else { throw ComponentAdapterError.invalid }
            return tag
        }.sorted()
        guard title.utf8.count <= 2048, tags.joined().utf8.count <= 1024, tags.count <= 64 else {
            throw ComponentAdapterError.limit
        }
        start = try TogglClock.parse(begun)
        if duration < 0 {
            guard row["stop"] == .null else { throw ComponentAdapterError.invalid }
            stop = nil
            seconds = 0
        } else {
            guard duration <= 366 * 86400 else { throw ComponentAdapterError.invalid }
            let end = start.addingTimeInterval(Double(duration))
            if let raw = row["stop"]?.stringValue {
                let actual = try TogglClock.parse(raw)
                guard abs(actual.timeIntervalSince(end)) < 1, actual >= start else { throw ComponentAdapterError.invalid }
                stop = actual
            } else {
                // Duration-only entries are closed even if the API returns null stop.
                guard row["stop"] == .null else { throw ComponentAdapterError.invalid }
                stop = end
            }
            seconds = duration
        }
    }

    func fields(_ scope: TogglScope, csv: Bool = false) -> [String:CJ] {
        var result: [String:CJ] = [
            "id":.string(id), "workspace":.string(String(scope.workspace)), "project":.string(String(scope.project)),
            "start":.string(start.ISO8601Format()), "stop":.string(stop?.ISO8601Format() ?? ""),
            "seconds":.int(seconds), "description":.string(title), "tags":.string(tags.joined(separator: ", "))
        ]
        if !csv { result["version"] = .string(version) }
        return result
    }
}
