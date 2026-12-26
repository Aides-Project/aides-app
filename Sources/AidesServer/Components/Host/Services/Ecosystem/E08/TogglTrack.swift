import AidesCore
import Foundation

struct TogglTrack: Sendable {
    let scope: TogglScope
    let send: @Sendable (ServiceCommand, [String], [URLQueryItem]) async throws -> ServiceResponse

    func fetch(_ path: [String], _ query: [URLQueryItem] = [], command: ServiceCommand = .get) async throws -> CJ {
        try Task.checkCancellation()
        let response = try await send(command, path, query)
        if response.status == 402 { throw ComponentAdapterError.unavailable }
        if response.status == 404 { throw ComponentAdapterError.conflict }
        try response.requireSuccess()
        guard [200, 201].contains(response.status) else { throw ComponentAdapterError.invalid }
        // Wrapping permits strict duplicate-key validation on nulls and arrays.
        let payload = Data("{\"value\":".utf8) + response.body + Data("}".utf8)
        guard let doc = try? ComponentJSONDocument.decode(payload, path: "Track",
            unsignedNumberKeys: ["user_id", "workspace_id", "project_id", "id"]),
              doc.objectValue?.count == 1, let row = doc["value"] else { throw ComponentAdapterError.invalid }
        return row
    }

    func verify(writing: Bool) async throws -> String {
        guard try await fetch(["me"])["id"] == .int(scope.user) else { throw ComponentAdapterError.denied }
        let project = scope.project != 0
        let target = try await fetch(project ? scope.root + ["projects",String(scope.project)] : scope.root)
        guard target["id"] == .int(project ? scope.project : scope.workspace),
              !project || target["workspace_id"] == .int(scope.workspace),
              !writing || !project || (target["active"] == .bool(true) && target["can_track_time"] != .bool(false)),
              let name = target["name"]?.stringValue, !name.isEmpty, name.utf8.count <= 512
        else { throw ComponentAdapterError.denied }
        return name
    }

    enum Timer: Sendable {
        case idle, other, running(TogglEntry)
    }
    func timer() async throws -> Timer {
        let row = try await fetch(["me","time_entries","current"])
        if row == .null { return .idle }
        guard try scope.contains(row) else { return .other }
        let entry = try TogglEntry(row, in: scope)
        guard entry.stop == nil else { throw ComponentAdapterError.invalid }
        return .running(entry)
    }

    func current(name: String) async throws -> CJ {
        var fields: [String:CJ] = ["source":.string(scope.account), "name":.string(name)]
        switch try await timer() {
        case .idle: fields["status"] = .string("idle")
        case .other: fields["status"] = .string("other")
        case let .running(entry):
            fields["status"] = .string("running")
            fields.merge(entry.fields(scope)) { old, _ in old }
            fields["seconds"] = .int(max(0, Int(Date.now.timeIntervalSince(entry.start))))
            fields["asOf"] = .string(Date.now.ISO8601Format())
        }
        return .object(fields)
    }

    func get(_ id: String) async throws -> TogglEntry {
        _ = try TogglScope.id(id)
        let row = try await fetch(["me","time_entries",id])
        let entry = try TogglEntry(row, in: scope)
        guard entry.id == id else { throw ComponentAdapterError.denied }
        return entry
    }

    func entries(_ from: Date, _ until: Date) async throws -> [TogglEntry] {
        guard until > from, until.timeIntervalSince(from) <= 32 * 86400 else {
            throw ComponentAdapterError.invalid
        }
        let data = try await fetch(["me","time_entries"], [
            .init(name:"start_date", value:from.ISO8601Format()), .init(name:"end_date", value:until.ISO8601Format())
        ])
        guard let rows = data.arrayValue else { throw ComponentAdapterError.invalid }
        guard rows.count < 1000 else { throw ComponentAdapterError.limit }
        var entries = [String:TogglEntry]()
        for row in rows where try scope.contains(row) {
            let entry = try TogglEntry(row, in: scope)
            guard entry.start >= from, entry.start < until else { continue }
            if let old = entries[entry.id], old != entry { throw ComponentAdapterError.conflict }
            entries[entry.id] = entry
        }
        return entries.values.sorted { ($0.start, $0.id) > ($1.start, $1.id) }
    }

    func report(_ operation: String, input: CJ, name: String) async throws -> CJ {
        let from = try TogglClock.parse(input["from"]?.stringValue ?? "", input: true)
        let until = try TogglClock.parse(input["until"]?.stringValue ?? "", input: true)
        let rows = try await entries(from, until)
        let closed = rows.filter { $0.stop != nil }
        if operation == "summary" {
            return .object(["source":.string(scope.account), "from":.string(from.ISO8601Format()),
                            "until":.string(until.ISO8601Format()), "closed":.int(closed.count),
                            "seconds":.int(closed.reduce(0) { $0 + $1.seconds }),
                            "unfinished":.int(rows.count - closed.count), "basis":.string("startInclusiveEndExclusive")])
        }
        let csv = operation == "compare"
        let selected = csv ? closed : rows
        guard selected.count <= 64 else { throw ComponentAdapterError.limit }
        var result: [String:CJ] = ["items":.array(selected.map { .object($0.fields(scope, csv: csv)) })]
        if !csv {
            result["source"] = .string(scope.account)
            result["name"] = .string(name)
        }
        guard try JSONEncoder().encode(result).count <= 30_000 else { throw ComponentAdapterError.limit }
        return .object(result)
    }
}
