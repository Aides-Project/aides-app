import AidesCore
import Foundation

extension WebDAVClient {
    /// PROPFIND is a bounded one-level snapshot, not a change feed. Do not
    /// publish a new baseline if even one child could not be read.
    func snapshot() async throws -> CJ {
        let version = "dav-lastmodified-v1"
        guard input == .object([:]) else { throw ComponentAdapterError.denied }
        if session.route.operation == "snapshot" {
            guard let cached = try await session.cachedSync(operation:"refresh",input:input,queryVersion:version),
                  var projection = cached.result.objectValue else {
                var fields = result("unavailable")
                fields["stale"] = .bool(true)
                fields["asOf"] = .string("")
                return .object(fields)
            }
            projection["stale"] = .bool(cached.stale)
            return .object(projection)
        }
        return try await session.sync(queryVersion:version) { _ in
            let found = try await find(path,depth:1)
            guard found.selfItem.kind == "folder", !found.selfItem.partial,
                  !found.children.contains(where:\.partial) else { throw ComponentAdapterError.conflict }
            let changes = found.children.sorted { a,b in
                a.modified == b.modified ? a.path.name < b.path.name : a.modified > b.modified
            }.prefix(8).enumerated().map { index,item in SyncChange.upsert(String(index),item.row) }
            return .page(changes,next:nil,baseline:nil)
        } project: { rows in
            let visible = rows.keys.sorted().compactMap { rows[$0] }
            let missing = visible.contains { $0["modified"] == .string("") }
            return .object(result(missing ? "partial" : visible.isEmpty ? "empty" : "ok", rows:visible))
        }
    }
}
