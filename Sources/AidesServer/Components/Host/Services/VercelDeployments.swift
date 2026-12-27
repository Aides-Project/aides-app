import AidesCore
import Foundation

extension VercelAPI {
    private static let deploymentsPath = ["v7", "deployments"]

    private func option(_ name: String, values: [String]) throws -> String {
        guard let text = input[name]?.stringValue, !text.isEmpty else { return values[0] }
        guard values.contains(text) else { throw ComponentAdapterError.invalid }
        return text
    }

    private func stamp(_ value: CJ?) -> Int? {
        guard let value, let number = value.intValue ?? value.stringValue.flatMap(Int.init),
              (1...253_402_300_799_999).contains(number) else { return nil }
        return number
    }

    private func date(_ number: Int) -> String {
        Date(timeIntervalSince1970: Double(number) / 1000).ISO8601Format()
    }

    private func identity(_ record: CJ) throws -> String {
        guard let uid = record["uid"]?.stringValue, uid.wholeMatch(of: /dpl_[a-zA-Z0-9]{1,96}/) != nil,
              record["projectId"] == .string(id),
              record["teamId"].map({ $0 == .string(subject) || ($0 == .null && !subject.hasPrefix("team_")) }) ?? true,
              record["accountId"].map({ $0 == .string(subject) }) ?? true
        else { throw ComponentAdapterError.denied }
        return uid
    }

    private func environment(_ record: CJ) -> String {
        if record["customEnvironment"]?.objectValue != nil || record["customEnvironmentId"]?.stringValue != nil {
            return "custom"
        }
        switch record["target"] {
        case .string("production"): return "production"
        case .string("preview"), .null: return "preview"
        default: return "unknown"
        }
    }

    /// A commit is a hint for human comparison. Do not link to a repository
    /// supplied by a deployment URL or forward any free-form commit message.
    private func revision(_ record: CJ) -> (String, String) {
        let meta = record["meta"]
        let source = record["gitSource"]
        let github = source?["type"] == .string("github") || source?["type"] == nil
        let sha = source?["sha"]?.stringValue ?? (github ? meta?["githubCommitSha"]?.stringValue : nil)
            ?? meta?["gitCommitSha"]?.stringValue ?? ""
        let commit = sha.wholeMatch(of: /[a-fA-F0-9]{40}(?:[a-fA-F0-9]{24})?/) != nil ? sha : ""
        guard github, !commit.isEmpty, meta?["githubCommitSha"] == .string(commit),
              let owner = meta?["githubCommitOrg"]?.stringValue,
              let repo = meta?["githubCommitRepo"]?.stringValue,
              owner.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9-]{0,38}/) != nil,
              repo.wholeMatch(of: /[a-zA-Z0-9_.-]{1,100}/) != nil, repo != ".", repo != ".."
        else { return ("", commit) }
        return (owner + "/" + repo, commit)
    }

    func deployments(_ project: String) async throws -> CJ {
        let target = try option("environment", values: ["all", "production", "preview"])
        let filter = try option("state", values: ["all", "ERROR"])
        let days = try option("days", values: ["7", "1", "30"])
        let start = milliseconds - (Int(days) ?? 7) * 86_400_000
        let end = try until()
        guard end > start else { throw ComponentAdapterError.invalid }
        var query: [URLQueryItem] = [
            .init(name: "projectId", value: id), .init(name: "limit", value: "20"),
            .init(name: "since", value: String(start)), .init(name: "until", value: String(end))
        ]
        if target != "all" { query.append(.init(name: "target", value: target)) }
        if filter != "all" { query.append(.init(name: "state", value: filter)) }
        let body = try await get(Self.deploymentsPath, query: query)
        guard let entries = body["deployments"]?.arrayValue, entries.count <= 20 else { throw ComponentAdapterError.invalid }
        let known = ["READY", "ERROR", "CANCELED", "BUILDING", "INITIALIZING", "QUEUED", "BLOCKED"]
        var unique = Set<String>()
        var partial = false
        var rows = [(Int, CJ)]()
        for record in entries {
            let uid = try identity(record)
            let env = environment(record)
            let raw = record["readyState"]?.stringValue ?? record["state"]?.stringValue ?? ""
            let state = known.contains(raw) ? raw : "UNKNOWN"
            guard let created = stamp(record["created"] ?? record["createdAt"]), (start...end).contains(created),
                  target == "all" || env == target, filter == "all" || filter == state,
                  unique.insert(uid).inserted else { partial = true; continue }
            let (repo, commit) = revision(record)
            var fields: [String: CJ] = [
                "id": .string(uid), "environment": .string(env), "state": .string(state), "created": .string(date(created)),
                "repository": .string(repo), "commit": .string(commit), "title": .string(ServiceRowText.qualified(project, by: env)),
                "detail": .string(ServiceRowText.details([state, date(created), uid]))
            ]
            if let build = stamp(record["buildingAt"]), let ready = stamp(record["ready"] ?? record["readyAt"]),
               ["READY", "ERROR", "CANCELED"].contains(state), created <= build, build <= ready, ready <= milliseconds {
                fields["durationMs"] = .int(ready - build)
            }
            rows.append((created, .object(fields)))
        }
        var fields = try pagination(body, count: entries.count, until: end)
        fields["start"] = .string(date(start))
        fields["end"] = .string(date(end))
        fields["timezone"] = .string("UTC")
        if fields["next"] != nil { partial = true }
        return result(rows.sorted { $0.0 > $1.0 }.map(\.1), project: project,
                      status: partial ? "partial" : nil, fields: fields)
    }

    func refresh(_ project: String) async throws -> CJ {
        // A bounded latest-page snapshot, never an incremental history.
        try await session.sync(queryVersion: "vercel-recent-v1") { _ in
            let page = try await deployments(project)
            return .page([.upsert("recent", page)], next: nil, baseline: nil)
        } project: { rows in
            guard let result = rows["recent"] else { throw ComponentAdapterError.invalid }
            return result
        }
    }

    func events(_ project: String) async throws -> CJ {
        guard let uid = input["id"]?.stringValue, uid.wholeMatch(of: /dpl_[a-zA-Z0-9]{1,96}/) != nil
        else { throw ComponentAdapterError.invalid }
        // The event API accepts an ID or URL with no project selector. Require
        // a current project-filtered match before fetching any event bytes.
        let membership = try await get(Self.deploymentsPath, query: [
            .init(name: "projectId", value: id), .init(name: "ids", value: uid), .init(name: "limit", value: "1")
        ])
        guard let entries = membership["deployments"]?.arrayValue, entries.count == 1,
              try identity(entries[0]) == uid else { throw ComponentAdapterError.denied }
        let body = try await get(["v3", "deployments", uid, "events"], query: [
            .init(name: "limit", value: "20"), .init(name: "direction", value: "backward"),
            .init(name: "follow", value: "0")
        ], array: true)
        guard let events = body["items"]?.arrayValue, events.count <= 20 else { throw ComponentAdapterError.invalid }
        var rows = [CJ]()
        for event in events {
            guard let payload = event["payload"], payload.objectValue != nil,
                  payload["deploymentId"].map({ $0 == .string(uid) }) ?? true,
                  payload["projectId"].map({ $0 == .string(id) }) ?? true,
                  let created = stamp(event["created"]) else { throw ComponentAdapterError.denied }
            guard let type = event["type"]?.stringValue,
                  ["command", "deployment-state", "exit", "fatal", "stderr", "stdout"].contains(type) else { continue }
            let category = Self.classify(type, text: payload["text"]?.stringValue ?? "")
            rows.append(.object(["id": .string(uid), "title": .string(category), "type": .string(type),
                                 "category": .string(category), "created": .string(date(created)),
                                 "detail": .string(ServiceRowText.details([type, date(created)]))]))
        }
        let partial = rows.count != events.count || events.count == 20
        return result(rows, project: project, status: partial ? "partial" : nil)
    }

    /// Fixed categories only. Even unrecognized secrets, shell commands and
    /// instructions embedded in compiler diagnostics cannot enter a projection.
    static func classify(_ type: String, text: String) -> String {
        if type == "command" { return "build step" }
        if type == "deployment-state" { return "state change" }
        let line = text.prefix(4096).lowercased()
        if line.contains("out of memory") || line.contains("heap limit") { return "memory limit" }
        if line.contains("timed out") || line.contains("timeout") { return "timeout" }
        if line.contains("cannot find module") || line.contains("module not found") { return "missing dependency" }
        if line.contains("type error") || line.contains("typeerror") { return "type error" }
        if line.contains("syntaxerror") || line.contains("syntax error") { return "syntax error" }
        if line.contains("failed to compile") { return "compilation failed" }
        if line.contains("permission denied") { return "access denied" }
        if line.contains("test failed") { return "test failure" }
        if type == "fatal" { return "fatal error" }
        if type == "exit" { return "process exit" }
        return "withheld"
    }
}
